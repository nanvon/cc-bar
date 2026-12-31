import Foundation
import os

nonisolated enum ConversationTitleIndex {
    struct ClaudeIndex: Sendable {
        var titles: [String: String]
        var projects: [String: String]
    }

    struct KettuTitles: Sendable {
        var claude: [String: String]
        var antigravity: [String: String]
    }

    /// 索引文件按 (mtime, size) 缓存解析结果：每轮扫描都会调用，但索引文件
    /// 只在新会话产生时才变化，未变化时跳过整个读盘 + 逐行解析。
    /// Claude / Codex 两个扫描器在并行的 detached task 里各自调用，用锁保护缓存。
    private struct CachedIndex<Value: Sendable>: Sendable {
        var mtime: Date
        var size: UInt64
        var value: Value
    }

    private static let codexCache = OSAllocatedUnfairLock<CachedIndex<[String: String]>?>(initialState: nil)
    private static let claudeCache = OSAllocatedUnfairLock<CachedIndex<ClaudeIndex>?>(initialState: nil)
    private static let customTitleCache = OSAllocatedUnfairLock<[String: CachedIndex<String?>]>(initialState: [:])
    private static let kettuCache = OSAllocatedUnfairLock<[String: CachedIndex<KettuTitles>]>(initialState: [:])

    /// Claude 桌面端为会话起的标题：`<项目目录>/<sessionId>/custom-title.json` 的 `customTitle`，
    /// 与桌面端侧栏显示一致。按 (mtime, size) 缓存，文件不存在或没有标题时返回 nil。
    static func claudeCustomTitle(sessionDirectory: URL) -> String? {
        let url = sessionDirectory.appendingPathComponent("custom-title.json")
        guard let stamp = fileStamp(at: url) else {
            customTitleCache.withLock { $0[url.path] = nil }
            return nil
        }
        if let cached = customTitleCache.withLock({ $0[url.path] }),
           cached.mtime == stamp.mtime, cached.size == stamp.size {
            return cached.value
        }
        let title = (try? Data(contentsOf: url))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .flatMap { clean($0["customTitle"] as? String) }
        customTitleCache.withLock { $0[url.path] = CachedIndex(mtime: stamp.mtime, size: stamp.size, value: title) }
        return title
    }

    static func codexTitles() -> [String: String] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/session_index.jsonl")
        guard let stamp = fileStamp(at: url) else { return [:] }
        if let cached = codexCache.withLock({ $0 }),
           cached.mtime == stamp.mtime, cached.size == stamp.size {
            return cached.value
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        // 分批 autoreleasepool：逐行 JSONSerialization 的 Objective-C 临时对象及时释放。
        forEachLineBatch(in: text) { batch in
            for line in batch {
                guard let data = line.data(using: .utf8),
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = root["id"] as? String,
                      let title = clean(root["thread_name"] as? String) else { continue }
                result[id] = title
            }
        }
        codexCache.withLock { $0 = CachedIndex(mtime: stamp.mtime, size: stamp.size, value: result) }
        return result
    }

    static func defaultKettuSessionsURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kettu/state/sessions.json")
    }

    /// Kettu 侧栏标题：`<Kettu 数据目录>/state/sessions.json` 中 `sessions` 数组的 `acpSessionId → title`。
    /// Claude Code 走 Agent SDK 不写 `history.jsonl`，Antigravity 库内标题是英文自动摘要，都从这里对齐 Kettu 侧栏。
    static func kettuTitles(at url: URL = defaultKettuSessionsURL()) -> KettuTitles {
        guard let stamp = fileStamp(at: url) else {
            kettuCache.withLock { $0[url.path] = nil }
            return KettuTitles(claude: [:], antigravity: [:])
        }
        if let cached = kettuCache.withLock({ $0[url.path] }),
           cached.mtime == stamp.mtime, cached.size == stamp.size {
            return cached.value
        }
        var titles = KettuTitles(claude: [:], antigravity: [:])
        if let data = try? Data(contentsOf: url),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let sessions = root["sessions"] as? [[String: Any]] {
            for session in sessions {
                guard let agent = session["agentId"] as? String,
                      let id = session["acpSessionId"] as? String, !id.isEmpty,
                      let title = clean(session["title"] as? String) else { continue }
                switch agent {
                case "claude-code":
                    if titles.claude[id] == nil { titles.claude[id] = title }
                case "antigravity":
                    if titles.antigravity[id] == nil { titles.antigravity[id] = title }
                default:
                    continue
                }
            }
        }
        kettuCache.withLock { $0[url.path] = CachedIndex(mtime: stamp.mtime, size: stamp.size, value: titles) }
        return titles
    }

    static func claudeIndex() -> ClaudeIndex {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/history.jsonl")
        guard let stamp = fileStamp(at: url) else {
            return ClaudeIndex(titles: [:], projects: [:])
        }
        if let cached = claudeCache.withLock({ $0 }),
           cached.mtime == stamp.mtime, cached.size == stamp.size {
            return cached.value
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return ClaudeIndex(titles: [:], projects: [:])
        }
        var titles: [String: String] = [:]
        var projects: [String: String] = [:]
        forEachLineBatch(in: text) { batch in
            for line in batch {
                guard let data = line.data(using: .utf8),
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = root["sessionId"] as? String else { continue }
                if titles[id] == nil, let title = clean(root["display"] as? String) {
                    titles[id] = title
                }
                if let project = root["project"] as? String, !project.isEmpty {
                    projects[id] = project
                }
            }
        }
        let index = ClaudeIndex(titles: titles, projects: projects)
        claudeCache.withLock { $0 = CachedIndex(mtime: stamp.mtime, size: stamp.size, value: index) }
        return index
    }

    /// 按 256 行一批遍历，每批包一个 autoreleasepool。索引文件可达数十 MB，
    /// 逐行解析产生的 Objective-C 临时对象若不及时释放会明显抬高扫描内存峰值。
    private static func forEachLineBatch(
        in text: String,
        batchLines: Int = 256,
        body: (ArraySlice<Substring>) -> Void
    ) {
        let lines = text.split(separator: "\n")
        var index = lines.startIndex
        while index < lines.endIndex {
            let end = min(index + batchLines, lines.endIndex)
            autoreleasepool {
                body(lines[index..<end])
            }
            index = end
        }
    }

    private static func fileStamp(at url: URL) -> (mtime: Date, size: UInt64)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let mtime = (attrs[.modificationDate] as? Date) ?? .distantPast
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return (mtime, size)
    }

    static func userMessage(from value: Any?) -> String? {
        if let string = value as? String { return clean(string) }
        guard let items = value as? [[String: Any]] else { return nil }
        for item in items where (item["type"] as? String) == "text" {
            if let title = clean(item["text"] as? String) { return title }
        }
        return nil
    }

    /// 兜底标题用的首条用户输入：排除客户端切换模型供应商时注入的上下文交接文本与中断标记，
    /// 让扫描器继续找后面的真实用户提问。
    static func fallbackUserTitle(from value: Any?) -> String? {
        guard let title = userMessage(from: value) else { return nil }
        if title.hasPrefix("Context handoff (full_thread_summary):") { return nil }
        if title.hasPrefix("[Request interrupted by user") { return nil }
        return title
    }

    static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = removingInjectedBlocks(raw)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty, !collapsed.hasPrefix("<") else { return nil }
        return String(collapsed.prefix(80))
    }

    /// 客户端追加在用户文本后面的标签块（如桌面端的 `<system-reminder>`）不是用户输入。
    /// 整块删除；没有闭合标签时从开标签处截断。用户自己粘贴的 HTML 等其他标签不动。
    private static let injectedTags = ["system-reminder"]

    private static func removingInjectedBlocks(_ text: String) -> String {
        var result = text
        for tag in injectedTags {
            while let open = result.range(of: "<\(tag)") {
                if let close = result.range(of: "</\(tag)>", range: open.upperBound..<result.endIndex) {
                    result.replaceSubrange(open.lowerBound..<close.upperBound, with: " ")
                } else {
                    result = String(result[..<open.lowerBound])
                }
            }
        }
        return result
    }
}
