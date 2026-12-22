import Foundation

/// 扫 `~/.codex/sessions/**/*.jsonl` + `~/.codex/archived_sessions/**/*.jsonl`，
/// 以及 Codex 压缩冷会话后的同名 `.jsonl.zst`（offset 按解压后的字节计）。
/// 关键事件：
///   - `type=turn_context`，`payload.model` 提供当前模型（保留渠道前缀，兼容日期后缀）。
///   - `type=event_msg/payload.type=thread_settings_applied`，嵌套 `service_tier` 提供当前 Fast 档位。
///   - `type=event_msg`，`payload.type=token_count`，`payload.info.last_token_usage` 是本次调用的真实 token；
///     使用 last_token_usage 直接累计；累计 total_token_usage 未变化的设置回显事件跳过。
/// Codex `input_tokens` 含 cache_read；GPT-5.6 若日志提供 `cache_write_tokens` 也需从普通输入扣掉。
///
/// fork 会话（`session_meta.payload.forked_from_id`）的 JSONL 会把父会话已有的整段历史
/// **逐字节重放**进新文件（只改写 timestamp），其中包含父会话全部 `token_count`；同一份历史
/// 因此出现在多个文件里。重放段没有任何事件级标记，也不能靠「`session_meta.id` 与文件自身
/// 不符」判定——fork 之后的新调用不会再写自己的 `session_meta`，同样挂在父 id 下。
/// 唯一可靠的判据是跨文件按 `(发出该记录的会话 id, 累计用量签名)` 去重：重放行与父文件里
/// 的原始行同键，fork 之后的新调用累计值更高、键不同，正常入账（做法同 Pi 的 `/fork` 去重）。
enum CodexJSONLScanner {
    /// 存储身份与定价键分开：保留整个渠道链，裸模型和末段仍沿用日期 / 大小写规则。
    nonisolated static func storageModel(_ model: String) -> String {
        // Cursor SDK 的 @上下文 / :速度是模型身份的一部分，不能按 Vertex 日期截断。
        let lower = model.lowercased()
        if lower.hasPrefix("cursor/") || lower.hasPrefix("magpie/cursor/") { return model }
        return legacyStorageModel(model)
    }

    /// 查价与存储用的模型标识。分组路由（`group/<id>`）按 Magpie 请求记录的 `response_id`
    /// 还原实际渠道和模型；没有对应记录时保留分组路由。
    nonisolated static func resolvedModelIdentity(
        _ loggedModel: String,
        responseID: String?,
        magpie: MagpieUsageIndex.Snapshot
    ) -> (identity: String, storage: String) {
        if loggedModel.lowercased().hasPrefix("group/"),
           let responseID, let route = magpie.routes[responseID] {
            return (route.identity, route.storageModel)
        }
        return (loggedModel, storageModel(loggedModel))
    }

    /// 用于核对已按旧规则保存的 Cursor 模型，不改变旧迁移的归一化语义。
    nonisolated static func legacyStorageModel(_ model: String) -> String {
        guard let slash = model.lastIndex(of: "/") else { return Pricing.normalize(model: model) }
        let end = model.index(after: slash)
        return String(model[..<end]) + Pricing.normalize(model: String(model[end...]))
    }

    struct ThreadSettings: Sendable, Equatable {
        var model: String?
        var speed: UsageSpeed
    }

    struct Result: Sendable {
        var entries: [UsageEntry]
        var conversationSeeds: [ConversationSeed]
        var newState: [String: ScanFileState]
        var newSeenIds: [String]
        var filesScanned: Int
        var linesParsed: Int
        var failedFileCount: Int
        /// 计入 `failedFileCount` 的可重试读取失败与原因，供诊断日志和界面提示；
        /// 历史证据与边界不符属于内容层面的确定结果，不在此列。
        var readFailures: [LogReadFailure] = []
        /// 仅 `historicalBoundary` 模式：根目录不可访问、文件读取失败或扫描中被移走的数量。
        /// 这类失败可重试，调用方不能把缺失的证据当成确定结果提交。
        var historicalTransientFailureCount = 0
        /// 本轮计入的去重键摘要，按对话 key 分组（见 `UsageMessageLedger`）。
        var ledger: [String: [UInt64]] = [:]
    }

    /// 文件级并发解析的最大并发数。codex 日志文件独立（会话互不重叠），
    /// 全量重扫 / 强制重算是主要耗时场景，多核并行收益明显；受限为 4 避免 IO 争抢过激。
    nonisolated private static let maxConcurrentFiles = 4

    nonisolated static func scan(
        previous: [String: ScanFileState],
        seenTokenIds: [String],
        onProgress: ScanProgressCallback? = nil
    ) async -> Result {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = [
            home.appendingPathComponent(".codex/sessions", isDirectory: true),
            home.appendingPathComponent(".codex/archived_sessions", isDirectory: true)
        ]
        return await scan(
            previous: previous,
            seenTokenIds: seenTokenIds,
            roots: roots,
            indexedTitles: ConversationTitleIndex.codexTitles(),
            magpieUsageURL: MagpieUsageIndex.defaultURL(),
            onProgress: onProgress
        )
    }

    /// 可注入日志根目录与标题索引，供脱敏 JSONL fixture 测试真实 byte-offset 扫描链路。
    /// 文件间并行解析（`maxConcurrentFiles` 路），结果按会话 UUID 升序合并，
    /// 解析结果与串行实现完全一致。
    /// - Parameter seenTokenIds: 上一轮持久化的跨文件去重键；缺省为空表示本轮从零建集合
    ///   （全量重扫走这条，测试同理）。
    /// - Parameter knownIDs: 消息账本里已计入的去重键摘要，与 `seenTokenIds` 一起去重。
    /// - Parameter minimumMtime: 非 nil 时只扫修改时间不早于该时刻的文件（周期受限重建用）。
    /// - Parameter historicalBoundary: 标识迁移用，从零重放到各文件已提交 offset；不定价，
    ///   截断 / 无效记录 / 末尾上下文不符的文件不产出证据；读取失败、根目录不可访问、
    ///   扫描中被移走的文件另计入 `historicalTransientFailureCount`。其返回进度不可用于增量续扫。
    /// - Parameter magpieUsageURL: Magpie 请求记录，用于还原 Codex 分组路由的实际渠道和模型；nil 时不读取。
    /// - Parameter onProgress: 非 nil 时按批回报一次扫描进度。
    nonisolated static func scan(
        previous: [String: ScanFileState],
        seenTokenIds: [String] = [],
        knownIDs: Set<UInt64> = [],
        roots: [URL],
        indexedTitles: [String: String],
        minimumMtime: Date? = nil,
        historicalBoundary: [String: ScanFileState]? = nil,
        magpieUsageURL: URL? = nil,
        onProgress: ScanProgressCallback? = nil
    ) async -> Result {
        let magpie = MagpieUsageIndex.shared.snapshot(url: magpieUsageURL)
        var filesByID: [String: JSONLFileDescriptor] = [:]
        var failedRootCount = 0
        var readFailures: [LogReadFailure] = []
        for root in roots {
            let enumeration = JSONLDirectoryEnumerator.enumerate(
                at: root,
                minimumMtime: minimumMtime,
                includeZstd: true
            )
            if enumeration.accessFailed || enumeration.enumerationIncomplete {
                failedRootCount += 1
                readFailures.append(LogReadFailure(path: root.path, reason: .directoryUnavailable))
            }
            for file in enumeration.files {
                let id = conversationID(from: file.url) ?? file.path
                if let historicalBoundary, (historicalBoundary[id]?.offset ?? 0) == 0 { continue }
                if let existing = filesByID[id] {
                    // mtime 相同（压缩与解压都保留原 mtime）时明文优先，与 Codex 一致。
                    if file.modificationTime > existing.modificationTime
                        || (file.modificationTime == existing.modificationTime && existing.isZstd && !file.isZstd) {
                        filesByID[id] = file
                    }
                } else {
                    filesByID[id] = file
                }
            }
        }
        // 按会话 ID 升序：Codex 会话 ID 是 UUIDv7，前 48 位就是创建时刻的毫秒时间戳，
        // 字典序即会话创建序，父会话一定排在由它 fork 出的会话之前。跨文件去重只保留
        // 首次出现的那条，顺序不确定时会改成丢掉父文件里的原始记录、留下 fork 重放的
        // 副本——后者的 timestamp 被改写成 fork 时刻，用量会归错天。
        let files = filesByID.values.sorted { lhs, rhs in
            let l = conversationID(from: lhs.url) ?? lhs.path
            let r = conversationID(from: rhs.url) ?? rhs.path
            return l == r ? lhs.path < rhs.path : l < r
        }

        var newState: [String: ScanFileState] = previous
        var entries: [UsageEntry] = []
        var seeds: [String: ConversationSeed] = [:]
        var linesParsed = 0
        var failedFileCount = failedRootCount
        var historicalTransientFailureCount = historicalBoundary == nil ? 0 : failedRootCount
        // 跨文件去重：fork 会话把父会话的整段 token_count 历史重放进自己的 JSONL，
        // 同一条记录因此出现在多个文件里。键为 `发出该记录的会话 id#累计用量签名`。
        var seen = SeenIDSet(seenTokenIds, known: knownIDs)
        var ledger: [String: [UInt64]] = [:]
        // 本批次内出现过 cache_write 的会话 key；避免每个文件收尾时对全部
        // 已累积 entries 做线性 contains（全量重扫时是平方级开销）。
        var cacheCreationKeys: Set<String> = []

        // 文件间并行解析：每批 maxConcurrentFiles 个，批内结果合并后再取下一批。
        // 合并严格按文件原始顺序进行：跨文件去重只保留首次出现的记录，顺序必须确定，
        // 否则 fork 重放行与父文件原始行谁被保留会随机漂移。cacheCreationKeys 同样在
        // 合并阶段收集——只有真正入账的记录才给会话补标。
        let totalFiles = files.count
        let maxConcurrent = Self.maxConcurrentFiles
        var offset = 0
        while offset < totalFiles {
            let end = min(offset + maxConcurrent, totalFiles)
            var batchResults: [(index: Int, result: CodexFileScanResult)] = []
            await withTaskGroup(of: (Int, CodexFileScanResult).self) { group in
                for index in offset..<end {
                    let file = files[index]
                    let stateKey = conversationID(from: file.url) ?? file.path
                    if let state = previous[stateKey], isUnchanged(state, file) {
                        batchResults.append((
                            index,
                            scanSingleFile(file: file, previous: previous, indexedTitles: indexedTitles,
                                           boundary: historicalBoundary?[stateKey], magpie: magpie)
                        ))
                    } else {
                        group.addTask {
                            (index, scanSingleFile(
                                file: file,
                                previous: previous,
                                indexedTitles: indexedTitles,
                                boundary: historicalBoundary?[stateKey],
                                magpie: magpie
                            ))
                        }
                    }
                }
                for await item in group {
                    batchResults.append(item)
                }
            }
            // 按文件原始顺序合并，保证 entries / seeds 顺序与串行实现一致
            batchResults.sort { $0.index < $1.index }
            for item in batchResults {
                let result = item.result
                if historicalBoundary != nil,
                   result.fileDisappeared || (result.readFailed && !result.evidenceRejected) {
                    historicalTransientFailureCount += 1
                }
                if result.fileDisappeared {
                    // sessions → archived_sessions 移动时会话 ID 不变；保留旧状态才能让
                    // 下轮从原 offset 续扫，不能删除后把整份归档从 0 重复计入。
                    newState[result.stateKey] = result.state
                    continue
                }
                newState[result.stateKey] = result.state
                linesParsed += result.linesParsed
                if result.readFailed {
                    failedFileCount += 1
                    if !result.evidenceRejected { readFailures.append(.classify(files[item.index].url)) }
                }
                // 去重放在合并阶段：单文件解析是并发的，不能共享 seen 集合；
                // batchResults 已按文件原始顺序排好，这里的插入顺序仍是确定的。
                for pending in result.entries {
                    if let key = pending.dedupeKey {
                        if seen.contains(key) { continue }
                        seen.insert(key)
                        ledger[pending.entry.conversationKey, default: []].append(SeenIDSet.digest(key))
                    }
                    entries.append(pending.entry)
                    if pending.hasCacheCreation {
                        cacheCreationKeys.insert(pending.entry.conversationKey)
                    }
                }
                if let seedKey = result.seedKey, let seed = result.seed {
                    seeds[seedKey] = seed
                }
            }
            offset = end
            if offset == totalFiles {
                onProgress?(ScanProgress(
                    app: .codex,
                    filesCompleted: totalFiles,
                    filesTotal: totalFiles,
                    linesParsed: linesParsed
                ))
            } else if onProgress != nil {
                onProgress?(ScanProgress(
                    app: .codex,
                    filesCompleted: offset,
                    filesTotal: totalFiles,
                    linesParsed: linesParsed
                ))
            }
        }

        // 批次内任意文件为该会话写过 cache_creation 的，统一补标（与串行全局集合语义一致）
        for key in seeds.keys where cacheCreationKeys.contains(key) {
            if var seed = seeds[key], !seed.cacheCreationAvailable {
                seed.cacheCreationAvailable = true
                seeds[key] = seed
            }
        }

        // 任一扫描根枚举不完整时不能把缺席文件当作已删除，保留旧 watermark。
        if failedRootCount == 0 {
            let alive = Set(files.map { conversationID(from: $0.url) ?? $0.path })
            for key in newState.keys where !alive.contains(key) {
                newState.removeValue(forKey: key)
            }
        }

        return Result(
            entries: entries,
            conversationSeeds: Array(seeds.values),
            newState: newState,
            // 控制集合大小：按插入顺序保留最近 N 条（见 SeenIDSet）。
            newSeenIds: seen.capped(to: SeenIDSet.defaultLimit),
            filesScanned: files.count,
            linesParsed: linesParsed,
            failedFileCount: failedFileCount,
            readFailures: readFailures,
            historicalTransientFailureCount: historicalTransientFailureCount,
            ledger: ledger
        )
    }

    /// 单文件解析出的一条待入账记录。是否真正入账由合并阶段的跨文件去重决定，
    /// 因此 `hasCacheCreation` 也要跟着记录走——被去掉的重放行不该给会话打上
    /// 「有 cache_creation」的标记，那条信息由保留下来的原始记录提供。
    private nonisolated struct PendingCodexEntry: Sendable {
        var entry: UsageEntry
        /// `发出该记录的会话 id#累计用量签名`；签名缺失时为 nil（不参与去重）。
        var dedupeKey: String?
        var hasCacheCreation: Bool
    }

    /// 单个文件的解析结果，供并发批处理合并。
    private nonisolated struct CodexFileScanResult: Sendable {
        var stateKey: String
        var state: ScanFileState
        var entries: [PendingCodexEntry]
        var seedKey: String?
        var seed: ConversationSeed?
        var linesParsed: Int
        var readFailed: Bool
        var fileDisappeared: Bool = false
        /// 历史证据与已提交边界不符（内容层面的确定结果），区别于可重试的读取失败。
        var evidenceRejected: Bool = false
    }

    /// 解析单个 JSONL 文件（无共享可变状态，可并发执行）。
    /// seed 的 cacheCreationAvailable 一律留给调用方在合并后统一补标：
    /// 本文件是否写过 cache_creation，要等跨文件去重筛掉重放行之后才算数。
    private nonisolated static func scanSingleFile(
        file: JSONLFileDescriptor,
        previous: [String: ScanFileState],
        indexedTitles: [String: String],
        boundary: ScanFileState? = nil,
        magpie: MagpieUsageIndex.Snapshot = MagpieUsageIndex.Snapshot()
    ) -> CodexFileScanResult {
        let url = file.url
        let path = file.path
        let filenameID = conversationID(from: url)
        let stateKey = filenameID ?? path
        let mtime = file.modificationTime

        var state = previous[stateKey] ?? ScanFileState(mtime: 0, offset: 0)
        // mtime 没变 & size 没变 → 跳过，用 state 元数据补种子。
        if boundary == nil, isUnchanged(state, file) {
            if let id = state.conversationID ?? filenameID {
                // 旧版本扫描过的文件没有记录分支 / 父对话 / 续接的原对话：只读一次首行的
                // session_meta 补齐，读到或确认没有后写回（空串表示已检查），之后不再读。
                if state.conversationGitBranch == nil || state.conversationParentSession == nil
                    || state.codexContinuationOf == nil {
                    let meta = firstLineSessionMeta(url: url)
                    if state.conversationGitBranch == nil {
                        state.conversationGitBranch = meta.flatMap(gitBranch(inSessionMeta:)) ?? ""
                    }
                    if state.conversationParentSession == nil {
                        state.conversationParentSession = meta.flatMap(parentThreadID(inSessionMeta:)) ?? ""
                    }
                    if state.codexContinuationOf == nil {
                        state.codexContinuationOf = meta.flatMap { Self.continuationThreadID(inSessionMeta: $0, ownSessionID: id) } ?? ""
                    }
                    // 旧状态里分段自己的 cwd 可能没记到（首条 session_meta 的 id 与文件名不同，
                    // 曾被当成重放行跳过），补读首行时一并补齐。
                    if (state.conversationCwd ?? "").isEmpty {
                        state.conversationCwd = meta.flatMap { $0["cwd"] as? String } ?? state.conversationCwd
                    }
                }
                let continuation = Self.continuationThread(of: id, in: state)
                var projectResolver = ConversationProjectResolver()
                return CodexFileScanResult(
                    stateKey: stateKey,
                    state: state,
                    entries: [],
                    seedKey: "codex:\(id)",
                    seed: ConversationSeed(
                        key: "codex:\(id)",
                        id: id,
                        app: .codex,
                        title: indexedTitles[id]
                            ?? continuation.flatMap { indexedTitles[$0] }
                            ?? state.fallbackTitle,
                        project: projectResolver.resolve(rawPath: state.conversationCwd ?? "", source: .cwd),
                        gitBranch: nonEmpty(state.conversationGitBranch),
                        sourcePath: path,
                        includesSubtasks: false,
                        cacheCreationAvailable: false,
                        parentKey: nonEmpty(state.conversationParentSession).map { "codex:\($0)" },
                        continuationKey: continuation.map { "codex:\($0)" }
                    ),
                    linesParsed: 0,
                    readFailed: false
                )
            }
            return CodexFileScanResult(
                stateKey: stateKey,
                state: state,
                entries: [],
                seedKey: nil,
                seed: nil,
                linesParsed: 0,
                readFailed: false
            )
        }
        // 文件被截断：offset 回到 0 重扫（此时仍由全局 seen 兜底防重复计费）。
        // 压缩日志按解压后的长度比较；明文压缩前已扫完的 offset 与它相等，从原处续扫。
        // 读不出解压长度时不重置，交给下面的读取报失败。
        if state.offset > 0,
           state.offset > (file.isZstd
               ? ZstdStreamReader.decompressedSize(of: file.url) ?? state.offset
               : file.size) {
            resetForTruncation(&state)
        }
        let startsFromBeginning = state.offset == 0

        var linesParsed = 0
        var currentModel = state.lastModel
        var currentSpeed = state.lastServiceTier ?? .standard
        var lastTotalUsageSignature = state.lastCodexTotalUsageSignature
        // 本文件自身的会话 ID：只由首条 session_meta（或文件名 UUID）决定，
        // 决定用量与会话种子的归属，绝不被 fork 重放进来的父会话 session_meta 覆盖。
        var ownSessionID = state.conversationID ?? filenameID
        // 发出当前这批记录的会话 ID：跟随每条 session_meta 变化，重放段里指向父会话。
        // 只用于生成跨文件去重键，让重放行与父文件里的原始行同键。
        var emittingSessionID = state.lastCodexEmittingSessionID ?? ownSessionID
        var sessionCwd = state.conversationCwd ?? ""
        var sessionBranch = nonEmpty(state.conversationGitBranch)
        var parentThread = nonEmpty(state.conversationParentSession)
        // 分页历史分段续接的原对话 id；首行 session_meta 的 `history_base.thread_id`。
        var continuationOf = nonEmpty(state.codexContinuationOf)
        // 是否已读过本文件自身的 session_meta。fork 文件里父会话的 session_meta 是原样重放的，
        // 不能定义元数据；分页分段的首行则相反，靠 `history_base` 认作自身那条（见下方判定）。
        var sawOwnMeta = !startsFromBeginning
        var fallbackTitle = state.fallbackTitle
        var timing = state.codexTiming ?? CodexTimingState()
        var entries: [PendingCodexEntry] = []
        var invalidHistoricalRecord = false
        // 按批流式解析：单文件不再把整份内容和全部行同时读进内存。
        let outcome = JSONLLineReader.streamLines(url: url, fromOffset: state.offset,
                                                 throughOffset: boundary?.offset) { batch in
            for line in batch {
                linesParsed += 1
                guard let data = line.data(using: .utf8),
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    invalidHistoricalRecord = true
                    continue
                }
                let type = root["type"] as? String

                if type == "session_meta", let payload = root["payload"] as? [String: Any] {
                    let metaID = (payload["id"] as? String) ?? (payload["session_id"] as? String)
                    if ownSessionID == nil { ownSessionID = metaID }
                    if let metaID { emittingSessionID = metaID }
                    // fork 文件里混着父会话原样重放的 session_meta，只有自身那条能定义会话元数据。
                    // 分页历史的分段反过来：首行 session_meta 的 id 就是原对话（文件名里才是分段 id），
                    // 它带 `history_base.thread_id` 指回自己，据此认作自身那条。
                    let historyBase = Self.continuationThreadID(inSessionMeta: payload, ownSessionID: ownSessionID)
                    let isOwnMeta = metaID == nil || metaID == ownSessionID
                        || (!sawOwnMeta && historyBase != nil && historyBase == metaID)
                    if isOwnMeta {
                        sessionCwd = (payload["cwd"] as? String) ?? sessionCwd
                        sessionBranch = Self.gitBranch(inSessionMeta: payload) ?? sessionBranch
                        parentThread = Self.parentThreadID(inSessionMeta: payload) ?? parentThread
                        if let historyBase, historyBase != ownSessionID, continuationOf == nil {
                            continuationOf = historyBase
                        }
                        sawOwnMeta = true
                    }
                    continue
                }

                if type == "event_msg",
                   let payload = root["payload"] as? [String: Any] {
                    let kind = payload["type"] as? String
                    if kind == "user_message" {
                        if fallbackTitle == nil {
                            fallbackTitle = ConversationTitleIndex.clean(payload["message"] as? String)
                        }
                        continue
                    }
                    if kind == "item_completed",
                       fallbackTitle == nil,
                       let item = payload["item"] as? [String: Any],
                       (item["type"] as? String) == "UserMessage" {
                        fallbackTitle = ConversationTitleIndex.userMessage(from: item["content"])
                        // 不 continue：同一条 item_completed 仍需走下方 updateTiming 记录请求发出时间。
                    }
                }

                if type == "turn_context" {
                    if let payload = root["payload"] as? [String: Any],
                       let m = payload["model"] as? String {
                        currentModel = m
                    }
                    continue
                }
                if let settings = threadSettings(from: root) {
                    if let model = settings.model {
                        currentModel = model
                    }
                    currentSpeed = settings.speed
                    continue
                }
                if Self.updateTiming(&timing, root: root, type: type) { continue }
                guard type == "event_msg",
                      let payload = root["payload"] as? [String: Any],
                      (payload["type"] as? String) == "token_count" else {
                    continue
                }
                guard let info = payload["info"] as? [String: Any],
                      let last = info["last_token_usage"] as? [String: Any] else {
                    continue
                }
                let totalSignature = totalUsageSignature(info["total_token_usage"] as? [String: Any])
                if totalSignature == lastTotalUsageSignature, totalSignature != nil { continue }
                let inputTotal = (last["input_tokens"] as? Int) ?? 0
                let cachedInput = (last["cached_input_tokens"] as? Int) ?? 0
                let cacheWrite = cacheWriteTokens(in: last)
                let output = (last["output_tokens"] as? Int) ?? 0
                let billableInput = max(0, inputTotal - cachedInput - cacheWrite)
                if output == 0 && billableInput == 0 && cachedInput == 0 && cacheWrite == 0 { continue }

                let ts: Date
                if let s = root["timestamp"] as? String,
                   let parsed = JSONLTimestamp.parse(s) {
                    ts = parsed
                } else {
                    invalidHistoricalRecord = true
                    ts = Date()
                }
                let loggedModel = currentModel ?? "unknown"
                guard let resolvedID = ownSessionID else { continue }
                if let totalSignature { lastTotalUsageSignature = totalSignature }
                // 输出 tokens 与 token_usage_record 一致才认定是同一次请求。
                let entryTiming = timing.pendingOutputTokens == output ? timing.pending : nil
                let responseID = timing.pendingOutputTokens == nil || timing.pendingOutputTokens == output
                    ? timing.pendingResponseID : nil
                timing.pending = nil
                timing.pendingOutputTokens = nil
                timing.pendingResponseID = nil
                let model: (identity: String, storage: String)
                if boundary == nil {
                    model = resolvedModelIdentity(loggedModel, responseID: responseID, magpie: magpie)
                } else {
                    model = (loggedModel, storageModel(loggedModel))
                }
                let cost = boundary == nil ? Pricing.costBreakdown(
                    app: .codex,
                    model: model.identity,
                    speed: currentSpeed,
                    input: billableInput,
                    output: output,
                    cacheRead: cachedInput,
                    cacheCreation: cacheWrite,
                    at: ts,
                    inputTotal: inputTotal
                ) : nil
                let entry = UsageEntry(
                    app: .codex,
                    conversationKey: "codex:\(resolvedID)",
                    model: model.storage,
                    speed: currentSpeed,
                    day: UsageDay.startOfDay(for: ts),
                    timestamp: ts,
                    inputTokens: billableInput,
                    outputTokens: output,
                    cacheReadTokens: cachedInput,
                    cacheCreationTokens: cacheWrite,
                    costUSD: cost?.total,
                    costBreakdown: cost,
                    timing: entryTiming
                )
                entries.append(PendingCodexEntry(
                    entry: entry,
                    dedupeKey: dedupeKey(
                        emittingSessionID: emittingSessionID,
                        totalUsageSignature: totalSignature
                    ),
                    hasCacheCreation: cacheWrite > 0
                ))
            }
        }
        // 打开 / 读取失败时丢弃本文件已解析的部分，watermark 保持原值，下轮重来。
        let newOffset: UInt64
        switch outcome {
        case let .success(offset):
            if let boundary,
               invalidHistoricalRecord || offset != boundary.offset
                || lastTotalUsageSignature != boundary.lastCodexTotalUsageSignature
                || currentModel != boundary.lastModel
                || currentSpeed != (boundary.lastServiceTier ?? .standard)
                || ownSessionID != boundary.conversationID {
                return CodexFileScanResult(stateKey: stateKey, state: state, entries: [],
                                           seedKey: nil, seed: nil, linesParsed: linesParsed, readFailed: true,
                                           evidenceRejected: true)
            }
            newOffset = offset
        case .missing:
            return CodexFileScanResult(
                stateKey: stateKey,
                state: state,
                entries: [],
                seedKey: nil,
                seed: nil,
                linesParsed: 0,
                readFailed: false,
                fileDisappeared: true
            )
        case .failed:
            return CodexFileScanResult(
                stateKey: stateKey,
                state: state,
                entries: [],
                seedKey: nil,
                seed: nil,
                linesParsed: 0,
                readFailed: true
            )
        }

        state.mtime = mtime
        state.offset = newOffset
        // 压缩日志不再追加（Codex 写入前先解压回明文），记下压缩大小，之后据此跳过解压。
        state.fileSize = file.isZstd ? file.size : nil
        state.lastModel = currentModel
        state.lastServiceTier = currentSpeed
        state.lastCodexTotalUsageSignature = lastTotalUsageSignature
        state.lastCodexEmittingSessionID = emittingSessionID
        state.codexTiming = timing.isEmpty ? nil : timing
        state.conversationID = ownSessionID
        state.conversationCwd = sessionCwd
        // 从头读过仍没有分支时记空串，避免之后按「未检查」再读首行。
        state.conversationGitBranch = sessionBranch ?? (startsFromBeginning ? "" : state.conversationGitBranch)
        // 父对话同理；旧版本从中途续扫、从没检查过的文件，补读一次首行。
        if let parentThread {
            state.conversationParentSession = parentThread
        } else if startsFromBeginning {
            state.conversationParentSession = ""
        } else if state.conversationParentSession == nil {
            state.conversationParentSession = firstLineSessionMeta(url: url).flatMap(Self.parentThreadID(inSessionMeta:)) ?? ""
        }
        // 续接的原对话也一样：分页分段的首行才有 history_base，旧状态没记录时补读一次。
        if let continuationOf {
            state.codexContinuationOf = continuationOf
        } else if startsFromBeginning {
            state.codexContinuationOf = ""
        } else if state.codexContinuationOf == nil {
            let meta = firstLineSessionMeta(url: url)
            state.codexContinuationOf = meta.flatMap { Self.continuationThreadID(inSessionMeta: $0, ownSessionID: ownSessionID) } ?? ""
            // 旧状态里分段自己的 cwd 也可能没记到，与续接关系一起补齐。
            if sessionCwd.isEmpty {
                sessionCwd = meta.flatMap { $0["cwd"] as? String } ?? sessionCwd
                state.conversationCwd = sessionCwd
            }
        }
        state.fallbackTitle = fallbackTitle

        var seedKey: String?
        var seed: ConversationSeed?
        if let id = ownSessionID {
            seedKey = "codex:\(id)"
            let continuation = Self.continuationThread(of: id, in: state)
            var projectResolver = ConversationProjectResolver()
            seed = ConversationSeed(
                key: seedKey!,
                id: id,
                app: .codex,
                title: indexedTitles[id] ?? continuation.flatMap { indexedTitles[$0] } ?? fallbackTitle,
                project: projectResolver.resolve(rawPath: sessionCwd, source: .cwd),
                gitBranch: sessionBranch,
                sourcePath: path,
                includesSubtasks: false,
                // 由调用方在跨文件去重之后统一补标（见 scan 收尾）。
                cacheCreationAvailable: false,
                parentKey: nonEmpty(state.conversationParentSession).map { "codex:\($0)" },
                continuationKey: continuation.map { "codex:\($0)" }
            )
        }
        return CodexFileScanResult(
            stateKey: stateKey,
            state: state,
            entries: entries,
            seedKey: seedKey,
            seed: seed,
            linesParsed: linesParsed,
            readFailed: false
        )
    }

    /// 文件自上次扫描后没有变化。明文比较 offset 与文件大小；压缩日志的 offset 是解压后的字节数，
    /// 改为比较上次读到结尾时记下的压缩大小（`fileSize`）。
    private nonisolated static func isUnchanged(_ state: ScanFileState, _ file: JSONLFileDescriptor) -> Bool {
        guard state.mtime == file.modificationTime else { return false }
        return file.isZstd ? state.fileSize == file.size : state.offset == file.size
    }

    private nonisolated static func conversationID(from url: URL) -> String? {
        let plainURL = JSONLDirectoryEnumerator.isZstd(url) ? url.deletingPathExtension() : url
        let name = plainURL.deletingPathExtension().lastPathComponent
        let pattern = #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#
        guard let range = name.range(of: pattern, options: .regularExpression) else { return nil }
        return String(name[range])
    }

    /// GPT-5.6 的 API usage 可将该字段放在顶层或 input / prompt token details。
    /// Codex 本地日志写作 `cache_write_input_tokens`，API 写作 `cache_write_tokens`，两种都认。
    /// 都没有时返回 0，不对未记录的缓存写入做推测。
    private nonisolated static let cacheWriteKeys = ["cache_write_tokens", "cache_write_input_tokens"]

    private nonisolated static func cacheWriteTokens(in usage: [String: Any]) -> Int {
        for field in cacheWriteKeys {
            if let value = usage[field] as? Int { return value }
        }
        for key in ["input_tokens_details", "prompt_tokens_details", "token_details"] {
            guard let details = usage[key] as? [String: Any] else { continue }
            for field in cacheWriteKeys {
                if let value = details[field] as? Int { return value }
            }
        }
        return 0
    }

    /// 保持为 internal，供脱敏 JSONL fixture 单测验证设置切换与默认回退。
    /// Codex 只区分 priority / fast；未设置或未知的 service_tier 统一按 Standard，避免缺省或新档位整段缺价。
    nonisolated static func speed(fromServiceTier value: String?) -> UsageSpeed {
        switch value?.lowercased() {
        case "priority", "fast": return .fast
        default: return .standard
        }
    }

    /// 解析 Codex 实际 JSONL 的嵌套设置事件；未携带或未识别的 service_tier 默认按 Standard。
    nonisolated static func threadSettings(from root: [String: Any]) -> ThreadSettings? {
        guard (root["type"] as? String) == "event_msg",
              let payload = root["payload"] as? [String: Any],
              (payload["type"] as? String) == "thread_settings_applied",
              let settings = payload["thread_settings"] as? [String: Any] else {
            return nil
        }
        return ThreadSettings(
            model: settings["model"] as? String,
            speed: speed(fromServiceTier: settings["service_tier"] as? String)
        )
    }

    /// 累计用量的稳定签名。Codex 切换线程设置时可能原样回显上一条 token_count；累计值相同即不是新请求。
    nonisolated static func totalUsageSignature(_ usage: [String: Any]?) -> String? {
        guard let usage else { return nil }
        let keys = [
            "input_tokens",
            "cached_input_tokens",
            "cache_write_tokens",
            "output_tokens",
            "reasoning_output_tokens",
            "total_tokens"
        ]
        let values = keys.map { String((usage[$0] as? Int) ?? 0) }
        guard values.contains(where: { $0 != "0" }) else { return nil }
        return values.joined(separator: ":")
    }

    /// 跨文件去重键：`发出该记录的会话 id#累计用量签名`。
    ///
    /// 用 `totalUsageSignature` 的完整六字段而不是单个 `total_tokens`：会话内累计值本该单调
    /// 递增（切换设置时回显的重复记录已由 `lastCodexTotalUsageSignature` 在解析阶段滤掉），
    /// 但 compact / 上下文重置若让累计值回落，单字段键就可能让两条真实记录撞键、误删其一。
    /// 六字段全部相同才判为同一条记录，代价只是每个键多约 35 字节。
    ///
    /// fork 重放的行连同父会话的 session_meta 一起搬过来，`emittingSessionID` 与累计签名都与
    /// 父文件里的原始行一致，因此天然同键。签名缺失（累计用量全 0 或没有该字段）时返回 nil，
    /// 不参与去重——宁可重复也不误删。
    nonisolated static func dedupeKey(
        emittingSessionID: String?,
        totalUsageSignature: String?
    ) -> String? {
        guard let emittingSessionID, let totalUsageSignature else { return nil }
        return "\(emittingSessionID)#\(totalUsageSignature)"
    }

    /// 文件被截断后，offset 与依赖前文的 Codex 解析上下文必须一起重置。
    nonisolated static func resetForTruncation(_ state: inout ScanFileState) {
        state.offset = 0
        state.lastModel = nil
        state.lastServiceTier = nil
        state.lastCodexTotalUsageSignature = nil
        state.lastCodexEmittingSessionID = nil
        state.codexTiming = nil
        // 续接的原对话随首行重新判定，避免文件被替换后沿用旧关系。
        state.codexContinuationOf = nil
    }

    /// 模型输出条目；其余条目（用户消息、命令、工具、子代理等）完成后才会发出下一次请求。
    nonisolated private static let modelItemTypes: Set<String> = ["Reasoning", "AgentMessage"]

    /// 处理计时相关记录，返回 true 表示该行已消费。
    /// - 非模型条目完成：记为下一次请求的发出时间；
    /// - 第一个模型条目开始：记为首字时间；
    /// - `token_usage_record`：模型输出结束（含工具调用参数），结算出等待 token_count 的计时。
    /// - `turn_aborted` / `task_started`：中断的请求等不到 `token_usage_record`，丢弃它留下的时间点，
    ///   否则会串到下一回合的第一次请求上，把中间的空闲时间算进生成时长。
    /// - `inter_agent_communication_metadata`：其他代理（子代理 / 父对话）的消息送达。已经出字的调用会被结束，
    ///   Codex 带着这条消息重新发起调用；被放弃的那次没有 `token_usage_record`，也没有中断记录。
    ///   这时丢掉首字时间，以消息送达时间作为重新发起的时间，否则两次调用之间的等待会被算进生成时长。
    /// fork 重放段会改写外层 timestamp 但保留条目里的原始毫秒，两者相差超过 2 秒的条目不参与计时。
    nonisolated static func updateTiming(_ timing: inout CodexTimingState, root: [String: Any], type: String?) -> Bool {
        if type == "inter_agent_communication_metadata" {
            if timing.firstTokenMs != nil {
                timing.firstTokenMs = nil
                timing.requestStartMs = (root["timestamp"] as? String)
                    .flatMap({ JSONLTimestamp.parse($0) })
                    .map { $0.timeIntervalSince1970 * 1000 }
            }
            timing.pendingResponseID = nil
            return true
        }
        if type == "event_msg",
           let kind = (root["payload"] as? [String: Any])?["type"] as? String,
           kind == "turn_aborted" || kind == "task_started" {
            // 新回合的请求发出时间由随后的用户消息条目给出；中断的请求发出时间作废。
            if kind == "turn_aborted" { timing.requestStartMs = nil }
            timing.firstTokenMs = nil
            timing.pendingResponseID = nil
            return true
        }
        if type == "token_usage_record" {
            let endMs = (root["timestamp"] as? String).flatMap({ JSONLTimestamp.parse($0) }).map { $0.timeIntervalSince1970 * 1000 }
            let payload = root["payload"] as? [String: Any]
            let usage = payload?["usage"] as? [String: Any]
            if let id = payload?["response_id"] as? String, !id.isEmpty {
                timing.pendingResponseID = id
            } else {
                timing.pendingResponseID = nil
            }
            if let start = timing.requestStartMs, let first = timing.firstTokenMs, let endMs,
               let output = usage?["output_tokens"] as? Int,
               let measured = RequestTiming(requestStartMs: start, firstTokenMs: first, endMs: endMs) {
                timing.pending = measured
                timing.pendingOutputTokens = output
            } else {
                timing.pending = nil
                timing.pendingOutputTokens = nil
            }
            timing.requestStartMs = nil
            timing.firstTokenMs = nil
            return true
        }
        guard type == "event_msg",
              let payload = root["payload"] as? [String: Any],
              (payload["type"] as? String) == "item_completed" else { return false }
        guard let started = (payload["started_at_ms"] as? NSNumber)?.doubleValue,
              let completed = (payload["completed_at_ms"] as? NSNumber)?.doubleValue,
              let loggedAt = (root["timestamp"] as? String).flatMap({ JSONLTimestamp.parse($0) }),
              abs(loggedAt.timeIntervalSince1970 * 1000 - completed) < 2000,
              let itemType = (payload["item"] as? [String: Any])?["type"] as? String
        else { return true }
        if modelItemTypes.contains(itemType) {
            if timing.firstTokenMs == nil { timing.firstTokenMs = started }
        } else if timing.firstTokenMs == nil {
            timing.requestStartMs = completed
        }
        return true
    }

    /// `session_meta.payload.git.branch`；字段缺失或为空时返回 nil。
    nonisolated static func gitBranch(inSessionMeta payload: [String: Any]) -> String? {
        guard let git = payload["git"] as? [String: Any] else { return nil }
        return nonEmpty(git["branch"] as? String)
    }

    /// 子代理 / Guardian 审查在自身 `session_meta` 里记录的父对话 ID：优先 `parent_thread_id`，
    /// 其次 `source.subagent.thread_spawn.parent_thread_id`；指向自身或缺失时返回 nil。
    /// 只认 `parent_thread_id`：用户手动 fork（只有 `forked_from_id`）是独立对话，不并入。
    nonisolated static func parentThreadID(inSessionMeta payload: [String: Any]) -> String? {
        let subagent = (payload["source"] as? [String: Any])?["subagent"] as? [String: Any]
        let spawn = subagent?["thread_spawn"] as? [String: Any]
        guard let parent = nonEmpty(payload["parent_thread_id"] as? String)
                ?? nonEmpty(spawn?["parent_thread_id"] as? String),
              parent != (payload["id"] as? String) else { return nil }
        return parent
    }

    /// 分页历史（`history_mode=paginated`）分段文件所指的原对话 id：
    /// - 旧格式：`session_meta.payload.history_base.thread_id`。
    /// - 新格式（Codex 0.173+）：`history_mode == "paginated"`，首行 `session_meta`
    ///   不再带 `history_base`，但其 `id` 仍是原对话 UUID、与分段文件自身 UUID（`ownSessionID`）不同。
    /// 手动 fork 另建 thread 并写 `forked_from_id`，且首行 `id` 与自身一致，不算续接段。字段缺失时返回 nil。
    nonisolated static func continuationThreadID(
        inSessionMeta payload: [String: Any],
        ownSessionID: String? = nil
    ) -> String? {
        guard nonEmpty(payload["forked_from_id"] as? String) == nil else { return nil }
        if let history = payload["history_base"] as? [String: Any] {
            return nonEmpty(history["thread_id"] as? String)
        }
        if (payload["history_mode"] as? String) == "paginated",
           let ownSessionID,
           let metaID = nonEmpty(payload["id"] as? String) ?? nonEmpty(payload["session_id"] as? String),
           metaID != ownSessionID {
            return metaID
        }
        return nil
    }

    /// 分段文件续接的原对话 id；不是分段（或指向自身）时返回 nil。
    nonisolated static func continuationThread(of id: String, in state: ScanFileState) -> String? {
        guard let thread = nonEmpty(state.codexContinuationOf), thread != id else { return nil }
        return thread
    }

    private nonisolated static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// 只读文件首行（Codex 首行固定是本会话的 session_meta）。
    /// 首行含完整 base_instructions，可能有几十 KB；超过 2MB 仍无换行视为异常，放弃。
    private nonisolated static func firstLineSessionMeta(url: URL) -> [String: Any]? {
        guard let data = JSONLLineReader.firstLine(url: url, maxBytes: 2 << 20),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["type"] as? String) == "session_meta",
              let payload = root["payload"] as? [String: Any]
        else { return nil }
        return payload
    }
}
