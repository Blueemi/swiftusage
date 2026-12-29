import Foundation

/// Local Amp threads and `amp threads export` share a format. Each update replaces the whole file,
/// so keep only the last complete summary of each thread, not an offset into the file.
public actor AmpSource: UsageSource {
    public nonisolated let provider = Provider.amp
    private nonisolated let root: URL
    private var threads: [String: (info: TranscriptInfo, data: UsageData)] = [:]

    public init(root: URL = AmpSource.defaultRoot) {
        self.root = root
    }

    public static var defaultRoot: URL {
        let data = URL.environment("XDG_DATA_HOME") ?? .home.appendingPathComponent(".local/share")
        return (URL.environment("AMP_DATA_DIR") ?? data.appendingPathComponent("amp")).appendingPathComponent("threads")
    }

    public nonisolated var watchedPaths: [String] { [root.path] }

    public func refresh(progress: (@Sendable (ScanProgress) -> Void)? = nil) async -> UsageData {
        let files = TranscriptFolders.files(in: root, depth: 0) { $0.hasPrefix("T-") && $0.hasSuffix(".json") }
        for (name, info) in files {
            if let old = threads[name]?.info, old.inode == info.inode, old.size == info.size, old.modified == info.modified { continue }
            guard let thread = JSONValue.object(file: URL(fileURLWithPath: info.path)),
                  let messages = thread["messages"] as? [[String: Any]] else { continue }
            var data = UsageData()
            data.transcriptCount = 1
            let start = JSONValue.date(thread["created"]) ?? JSONValue.date(messages.first?["createdAt"])
            if let start { data.sessionStarts = [start.timeIntervalSince1970] }
            for message in messages {
                let role = message["role"] as? String
                // Tool results travel as user messages too.
                if role == "user" {
                    let blocks = message["content"] as? [[String: Any]]
                    guard message["content"] is String || blocks?.contains(where: { $0["type"] as? String != "tool_result" }) == true else { continue }
                } else if role != "assistant" { continue }
                let usage = message["usage"] as? [String: Any]
                guard let time = JSONValue.date(usage?["timestamp"]) ?? JSONValue.date(message["createdAt"]) ?? start else { continue }
                let bucket = FileRecord.bucket(time.timeIntervalSince1970)
                data.messageBuckets[bucket, default: 0] += 1
                guard role == "assistant", let usage, let input = usage.int("inputTokens"), let output = usage.int("outputTokens"),
                      let read = usage.int("cacheReadInputTokens"), let write = usage.int("cacheCreationInputTokens") else { continue }
                // totalInputTokens already includes both cache counts.
                let tokens = TokenCounts(input: input, output: output, cacheRead: read, cacheWrite: write)
                if tokens.total > 0 {
                    data.usage.append(UsageRecord(bucket: bucket, model: usage["model"] as? String ?? "unknown", tokens: tokens))
                }
            }
            threads[name] = (info, data)
        }
        return UsageData.merged(threads.values.map(\.data))
    }

    public func rebuild(progress: (@Sendable (ScanProgress) -> Void)? = nil) async -> UsageData {
        threads.removeAll()
        return await refresh(progress: progress)
    }

    public func save() {}
}
