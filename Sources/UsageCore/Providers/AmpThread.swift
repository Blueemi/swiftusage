import Foundation

/// One Amp thread, as older versions kept it on disk and as `amp threads export` prints it.
struct AmpThread {
    var id: String
    var record = FileRecord(isSubagent: false)
    /// How many messages it has, to tell the fuller of two copies.
    var length: Int
    /// When it last changed, in seconds since 1970.
    var updated: Double?
    /// Whether the agent was in the middle of a turn.
    var isBusy = false

    /// What marks a user message Amp sent itself: a schedule, another thread, a finished subagent, an event.
    private static let generated = ["fromAutomation", "fromExecutorThreadID", "fromToolUseID", "fromSubagentToolUseID",
                                    "fromSubagentToolUseIDs", "fromEventSubscriber", "spaceEvent", "spaceProjectEvent",
                                    "spaceSlackChannelsEvent", "puckEvent"]

    /// Nil when `data` isn't a whole thread.
    init?(_ data: Data, fallbackID: String) {
        guard let thread = Self.parse(data), let messages = thread["messages"] as? [[String: Any]] else { return nil }
        let id = SavedLogin.text(thread["id"]) ?? fallbackID
        self.id = id
        length = messages.count
        let meta = thread["meta"] as? [String: Any] ?? [:]
        let state = meta["lastKnownAgentState"] as? [String: Any]
        updated = [Self.time(thread["updatedAt"]), Self.time(state?["updatedAt"])].compactMap { $0 }.max()
        if let state = state?["state"] as? String { isBusy = state != "idle" }
        // A conversation imported from another coding agent is that agent's.
        if meta.values.contains(where: { ($0 as? [String: Any])?["sourceThreadID"] != nil }) { return }

        let start = Self.time(thread["created"]) ?? messages.lazy.compactMap(Self.time).first
        guard let start else { return }
        let mode = SavedLogin.text(thread["agentMode"]) ?? SavedLogin.text(meta["agentMode"])
        let pinned = [["threadModel", "model"], ["modelPin", "model"], ["agent", "model"], ["customAgentDisplay", "model"]]
            .lazy.compactMap { SavedLogin.text(meta[path: $0[0], $0[1]]) }.first ?? mode.flatMap { $0.contains("/") ? $0 : nil }
        // For some months of 2026 Amp left the model out, so the mode it ran in names it.
        let unnamed = pinned ?? mode.map { "amp-" + $0 } ?? "unknown"

        // Older threads list each call's time and model in a ledger, without the cache's tokens.
        var ledger = (thread[path: "usageLedger", "events"] as? [[String: Any]] ?? []).enumerated().map { (index: $0.offset, event: $0.element) }
        func isReply(_ event: [String: Any]) -> Bool {
            event["toolUseID"] == nil && (event["operationType"] as? String ?? "inference") == "inference"
        }
        var ledgerByMessage: [Int: Int] = [:]
        for (index, event) in ledger where isReply(event) {
            if let message = (event["toMessageId"] as? NSNumber)?.intValue, ledgerByMessage[message] == nil { ledgerByMessage[message] = index }
        }
        var replied = false
        var covered: Set<Int> = []
        var coveredTools: Set<String> = []

        var time = start
        var model: String?
        for (index, message) in messages.enumerated() {
            let role = message["role"] as? String
            let number = (message["messageId"] as? NSNumber)?.intValue
            let key = SavedLogin.text(message["protocolMessageID"]) ?? id + "/" + (number.map(String.init) ?? "#\(index)")
            let usage = message["usage"] as? [String: Any]
            let entry = role == "assistant" ? number.flatMap { ledgerByMessage[$0] } : nil
            let logged = entry.map { ledger[$0].event }
            // A message without a time of its own came after the one before it.
            time = Self.time(message) ?? Self.time(logged?["timestamp"]) ?? time
            let bucket = FileRecord.bucket(time)
            let blocks = message["content"] as? [[String: Any]] ?? []

            // Subagents' calls have no time of their own and count with the tool result that brought them.
            for (runIndex, run) in (message["subagentRuns"] as? [[String: Any]] ?? []).enumerated() {
                if let tool = run["toolUseID"] as? String { coveredTools.insert(tool) }
                for (position, response) in (run["responses"] as? [[String: Any]] ?? []).enumerated() {
                    let name = SavedLogin.text(response["messageID"]) ?? "\(key)/\(runIndex)/\(position)"
                    add(response["usage"] as? [String: Any], key: name, bucket: bucket, fallback: "unknown")
                }
            }
            for block in blocks where block["type"] as? String == "tool_result" {
                guard let calls = block[path: "run", "~debug", "inferences"] as? [[String: Any]], !calls.isEmpty else { continue }
                let tool = block["toolUseID"] as? String ?? key
                coveredTools.insert(tool)
                for (position, call) in calls.enumerated() {
                    add(call["usage"] as? [String: Any], key: "\(id)/\(tool)/\(position)", bucket: bucket, fallback: "unknown")
                }
            }

            switch role {
            case "assistant":
                record.messages[JSONLine.key("amp", key)] = bucket
                if var usage, Self.tokens(usage) != nil {
                    if let entry { covered.insert(entry) }
                    replied = true
                    if SavedLogin.text(usage["model"]) == nil { usage["model"] = logged?["model"] }
                    model = SavedLogin.text(usage["model"]) ?? model
                    add(usage, key: key, bucket: bucket, fallback: model ?? unnamed)
                }
            case "user":
                if Self.isPrompt(message, blocks: blocks) { record.messages[JSONLine.key("amp", key)] = bucket }
            default: break
            }
        }

        // What only the ledger has: titles, and tools whose calls weren't kept with their result.
        ledger.removeAll { index, event in
            if let tool = event["toolUseID"] as? String { return coveredTools.contains(tool) }
            // A reply's entry that names no message is taken to be one of those already counted.
            return covered.contains(index) || (replied && isReply(event) && event["toMessageId"] == nil)
        }
        for (index, event) in ledger {
            let counts = event["tokens"] as? [String: Any] ?? [:]
            var usage: [String: Any] = ["inputTokens": counts["input"] ?? 0, "outputTokens": counts["output"] ?? 0]
            usage["cacheReadInputTokens"] = counts["cacheReadInputTokens"]
            usage["cacheCreationInputTokens"] = counts["cacheCreationInputTokens"]
            usage["model"] = event["model"]
            let name = SavedLogin.text(event["id"]) ?? "\(id)/ledger/\(index)"
            add(usage, key: name, bucket: FileRecord.bucket(Self.time(event["timestamp"]) ?? start), fallback: unnamed)
        }
        if !record.messages.isEmpty || !record.usage.isEmpty { record.sessionStart = start }
    }

    private mutating func add(_ usage: [String: Any]?, key: String, bucket: Int32, fallback: String) {
        guard let usage, let tokens = Self.tokens(usage) else { return }
        let features = usage["features"] as? [String] ?? []
        // `plaid` is Amp's name for ultrafast serving.
        let speed: Speed = features.contains("plaid") ? .ultrafast : features.contains("fast") ? .fast : .standard
        let at = Self.time(usage["timestamp"]).map(FileRecord.bucket) ?? bucket
        record.usage[JSONLine.key("amp", key)] = UsageRecord(bucket: at, model: SavedLogin.text(usage["model"]) ?? fallback,
                                                             tokens: tokens, speed: speed)
    }

    /// `inputTokens` leaves out the cache's reads and writes; `totalInputTokens` has them all.
    private static func tokens(_ usage: [String: Any]) -> TokenCounts? {
        guard var input = usage.int("inputTokens"), let output = usage.int("outputTokens"),
              let read = usage.int("cacheReadInputTokens"), let write = usage.int("cacheCreationInputTokens") else { return nil }
        if usage["inputTokens"] == nil || usage["inputTokens"] is NSNull, let total = usage.int("totalInputTokens") {
            input = max(0, total - read - write)
        }
        let tokens = TokenCounts(input: input, output: output, cacheRead: read, cacheWrite: write)
        return tokens.total > 0 ? tokens : nil
    }

    /// Whether a person wrote this user message. Tool results and what Amp adds itself travel as user
    /// messages too.
    private static func isPrompt(_ message: [String: Any], blocks: [[String: Any]]) -> Bool {
        if message["content"] is String { return true }
        let meta = message["meta"] as? [String: Any] ?? [:]
        if meta["countsAsUserActivity"] as? Bool == false { return false }
        for name in generated {
            switch meta[name] {
            case nil, is NSNull: continue
            case let flag as Bool where !flag: continue
            case let list as [Any] where list.isEmpty: continue
            case let text as String where text.isEmpty: continue
            default: return false
            }
        }
        return blocks.contains { block in
            guard block["type"] as? String != "tool_result", block["hidden"] as? Bool != true else { return false }
            return (block["text"] as? String)?.prefix(300).contains("This message comes from Amp, not from the user.") != true
        }
    }

    private static func time(_ value: Any?) -> Double? {
        value == nil ? nil : JSONValue.date(value)?.timeIntervalSince1970
    }

    private static func time(_ message: [String: Any]) -> Double? {
        time(message[path: "usage", "timestamp"]) ?? time(message["createdAt"]) ?? time(message[path: "meta", "sentAt"])
    }

    private static func parse(_ data: Data) -> [String: Any]? {
        if let object = JSONValue.object(data) { return object }
        // Text cut in the middle of an emoji leaves half a surrogate pair, which Foundation refuses.
        guard data.range(of: Data(#"\ud"#.utf8)) != nil || data.range(of: Data(#"\uD"#.utf8)) != nil else { return nil }
        return JSONValue.object(mended(data))
    }

    /// `data` with every escaped surrogate replaced. Only conversation text is touched by that.
    static func mended(_ data: Data) -> Data {
        var bytes = [UInt8](data)
        var index = 0
        while index + 1 < bytes.count {
            guard bytes[index] == 0x5C else { index += 1; continue }
            if bytes[index + 1] == 0x75, index + 5 < bytes.count, bytes[index + 2] | 0x20 == 0x64,
               (0x38...0x39).contains(bytes[index + 3]) || (0x61...0x66).contains(bytes[index + 3] | 0x20) {
                bytes.replaceSubrange(index + 2...index + 5, with: Array("fffd".utf8))
                index += 6
            } else {
                index += 2
            }
        }
        return Data(bytes)
    }
}
