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
        (URL.environment("AMP_DATA_DIR") ?? .home.appendingPathComponent(".local/share/amp")).appendingPathComponent("threads")
    }

    public nonisolated var watchedPaths: [String] { [root.path] }

    public func refresh(progress: (@Sendable (ScanProgress) -> Void)? = nil) async -> UsageData {
        let files = TranscriptFolders.files(in: root, depth: 0) { $0.hasPrefix("T-") && $0.hasSuffix(".json") }
        threads = threads.filter { files[$0.key] != nil }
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
                let usage = message["usage"] as? [String: Any]
                guard let time = JSONValue.date(usage?["timestamp"]) ?? JSONValue.date(message["createdAt"]) ?? start else { continue }
                let bucket = FileRecord.bucket(time.timeIntervalSince1970)
                // Subagent calls have no time of their own. Count them at the tool result, without
                // adding their messages to the main conversation.
                for run in message["subagentRuns"] as? [[String: Any]] ?? [] {
                    for response in run["responses"] as? [[String: Any]] ?? [] {
                        if let record = Self.record(response["usage"] as? [String: Any], bucket: bucket) { data.usage.append(record) }
                    }
                }
                // Tool results travel as user messages too.
                if role == "user" {
                    let blocks = message["content"] as? [[String: Any]]
                    guard message["content"] is String || blocks?.contains(where: { $0["type"] as? String != "tool_result" }) == true else { continue }
                } else if role != "assistant" { continue }
                data.messageBuckets[bucket, default: 0] += 1
                if role == "assistant", let record = Self.record(usage, bucket: bucket) { data.usage.append(record) }
            }
            threads[name] = (info, data)
        }
        return UsageData.merged(threads.values.map(\.data))
    }

    private static func record(_ usage: [String: Any]?, bucket: Int32) -> UsageRecord? {
        guard let usage, let input = usage.int("inputTokens"), let output = usage.int("outputTokens"),
              let read = usage.int("cacheReadInputTokens"), let write = usage.int("cacheCreationInputTokens") else { return nil }
        // totalInputTokens already includes both cache counts.
        let tokens = TokenCounts(input: input, output: output, cacheRead: read, cacheWrite: write)
        guard tokens.total > 0 else { return nil }
        return UsageRecord(bucket: bucket, model: usage["model"] as? String ?? "unknown", tokens: tokens)
    }

    public func rebuild(progress: (@Sendable (ScanProgress) -> Void)? = nil) async -> UsageData {
        threads.removeAll()
        return await refresh(progress: progress)
    }

    public func save() {}
}
