import Foundation
import Synchronization
import Testing
@testable import UsageCore

struct ProviderTests {
    let utc = DayClock(timeZone: TimeZone(identifier: "UTC")!)
    let now = Date(timeIntervalSince1970: Timestamp.parse("2026-10-18T20:00:00Z")!)

    private func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    @Test func ampReplacesWholeThreadsAndSkipsToolResults() async throws {
        let home = try TempProjects()
        let source = AmpSource(root: home.root)
        let thread = #"""
        {"created":1792353600000,"messages":[
          {"role":"user","content":[{"type":"text"}]},
          {"role":"assistant","usage":{"timestamp":"2026-10-18T21:00:00Z","model":"test","inputTokens":7,"outputTokens":3,"totalInputTokens":37,"cacheReadInputTokens":20,"cacheCreationInputTokens":10}},
          {"role":"user","content":[{"type":"tool_result"}],"subagentRuns":[{"responses":[{"usage":{"model":"child","outputTokens":5}}]}]}
        ]}
        """#
        try home.write("T-one.json", [thread])
        let first = await source.refresh()
        #expect(first.sessionStarts == [1792353600])
        #expect(first.messageBuckets.values.reduce(0, +) == 2)
        #expect(first.usage.map(\.tokens) == [TokenCounts(input: 7, output: 3, cacheRead: 20, cacheWrite: 10), TokenCounts(output: 5)])
        try home.write("T-one.json", ["{"])
        #expect(await source.refresh().sameHistory(as: first))
        try home.write("T-one.json", [thread.replacingOccurrences(of: "test", with: "another")])
        let updated = await source.refresh()
        #expect(updated.usage.map(\.model) == ["another", "child"])
        try FileManager.default.moveItem(at: home.root.appendingPathComponent("T-one.json"), to: home.root.appendingPathComponent("T-two.json"))
        #expect(await source.refresh().sameHistory(as: updated))
    }

    // MARK: Codex

    private func codexUsage(_ input: Int, cached: Int, output: Int) -> [String: Any] {
        ["input_tokens": input, "cached_input_tokens": cached, "output_tokens": output, "reasoning_output_tokens": 1, "total_tokens": input + output]
    }

    private func codexTokenCount(_ time: String, last: [String: Any], total: [String: Any]) -> String {
        json(["timestamp": time, "type": "event_msg", "payload": ["type": "token_count", "info": ["last_token_usage": last, "total_token_usage": total]]])
    }

    /// A UUIDv7 made at `time`, as Codex names threads and turns.
    private func uuid7(_ time: String, _ tail: UInt64 = 0) -> String {
        let hex = String(UInt64(Timestamp.parse(time)! * 1000), radix: 16)
        let padded = String(repeating: "0", count: 12 - hex.count) + hex
        return "\(padded.prefix(8))-\(padded.suffix(4))-7000-8000-\(String(format: "%012x", tail))"
    }

    @Test func codexCountsEachResponseOnceAndSkipsForkReplays() async throws {
        let home = try TempProjects()
        let thread = uuid7("2026-10-18T10:00:00Z", 1)
        let fork = uuid7("2026-10-18T11:00:00Z", 2)
        let first = codexUsage(1000, cached: 600, output: 50)
        let second = codexUsage(2000, cached: 1500, output: 70)
        try home.write("sessions/2026/10/18/rollout-2026-10-18T10-00-00-\(thread).jsonl", [
            json(["timestamp": "2026-10-18T10:00:00Z", "type": "session_meta", "payload": ["id": thread, "timestamp": "2026-10-18T10:00:00Z", "source": "cli"]]),
            json(["timestamp": "2026-10-18T10:00:01Z", "type": "turn_context", "payload": ["turn_id": uuid7("2026-10-18T10:00:01Z"), "model": "gpt-5.5"]]),
            json(["timestamp": "2026-10-18T10:00:02Z", "type": "event_msg", "payload": ["type": "item_completed", "item": ["type": "UserMessage", "id": "item-1"]]]),
            codexTokenCount("2026-10-18T10:00:03Z", last: first, total: first),
            // Repeated with nothing new: not another response.
            codexTokenCount("2026-10-18T10:00:04Z", last: first, total: first),
            codexTokenCount("2026-10-18T10:00:05Z", last: second, total: codexUsage(3000, cached: 2100, output: 120)),
        ])
        // A fork replays its parent's turn (older turn ID), then has one of its own with per-response records.
        try home.write("archived_sessions/rollout-2026-10-18T11-00-00-\(fork).jsonl", [
            json(["timestamp": "2026-10-18T11:00:00Z", "type": "session_meta", "payload": ["id": fork, "timestamp": "2026-10-18T11:00:00Z", "forked_from_id": thread]]),
            json(["timestamp": "2026-10-18T11:00:00Z", "type": "session_meta", "payload": ["id": thread, "timestamp": "2026-10-18T10:00:00Z"]]),
            json(["timestamp": "2026-10-18T11:00:00Z", "type": "turn_context", "payload": ["turn_id": uuid7("2026-10-18T10:00:01Z"), "model": "gpt-5.5"]]),
            json(["timestamp": "2026-10-18T11:00:00Z", "type": "event_msg", "payload": ["type": "item_completed", "item": ["type": "UserMessage", "id": "item-1"]]]),
            codexTokenCount("2026-10-18T11:00:00Z", last: first, total: first),
            json(["timestamp": "2026-10-18T11:00:01Z", "type": "turn_context", "payload": ["turn_id": uuid7("2026-10-18T11:00:01Z"), "model": "gpt-6"]]),
            json(["timestamp": "2026-10-18T11:00:02Z", "type": "event_msg", "payload": ["type": "item_completed", "item": ["type": "UserMessage", "id": "item-1"]]]),
            json(["timestamp": "2026-10-18T11:00:03Z", "type": "event_msg", "payload": ["type": "token_usage_record", "thread_id": fork, "response_id": "resp_1", "usage": codexUsage(500, cached: 100, output: 10)]]),
            codexTokenCount("2026-10-18T11:00:04Z", last: codexUsage(500, cached: 100, output: 10), total: codexUsage(9999, cached: 0, output: 1)),
        ])

        let data = await TranscriptIndex<CodexTranscripts>(root: home.root, cacheURL: nil).refresh()
        let stats = StatsBuilder.build(data, range: .all, now: now, clock: utc)
        #expect(data.usage.count == 3)
        #expect(stats.sessions == 2)
        #expect(stats.messages == 2)
        let gpt55 = try #require(stats.models.first { $0.name == "GPT-5.5" })
        #expect(gpt55.tokens == TokenCounts(input: 400 + 500, output: 120, cacheRead: 2100))
        let gpt6 = try #require(stats.models.first { $0.name == "GPT-6" })
        #expect(gpt6.tokens == TokenCounts(input: 400, output: 10, cacheRead: 100))
    }

    @Test func codexCountWrittenBeforeItsRecordIsOneResponse() async throws {
        let home = try TempProjects()
        let thread = uuid7("2026-10-18T10:00:00Z", 1)
        let usage = codexUsage(100, cached: 0, output: 10)
        try home.write("sessions/2026/10/18/rollout-x-\(thread).jsonl", [
            json(["timestamp": "2026-10-18T10:00:00Z", "type": "session_meta", "payload": ["id": thread, "timestamp": "2026-10-18T10:00:00Z"]]),
            json(["timestamp": "2026-10-18T10:00:01Z", "type": "turn_context", "payload": ["turn_id": uuid7("2026-10-18T10:00:01Z"), "model": "gpt-5.5"]]),
            codexTokenCount("2026-10-18T10:00:03Z", last: usage, total: usage),
            json(["timestamp": "2026-10-18T10:00:04Z", "type": "event_msg", "payload": ["type": "token_usage_record", "thread_id": thread, "response_id": "r1", "usage": usage]]),
            codexTokenCount("2026-10-18T10:00:05Z", last: usage, total: usage),
        ])
        let data = await TranscriptIndex<CodexTranscripts>(root: home.root, cacheURL: nil).refresh()
        #expect(data.usage.map(\.tokens.total) == [110])

        // Two counts, then their two records.
        let first = codexUsage(100, cached: 0, output: 10), second = codexUsage(200, cached: 0, output: 20)
        try home.write("sessions/2026/10/18/rollout-y-\(thread).jsonl", [
            json(["timestamp": "2026-10-18T10:00:00Z", "type": "session_meta", "payload": ["id": thread, "timestamp": "2026-10-18T10:00:00Z"]]),
            json(["timestamp": "2026-10-18T10:00:01Z", "type": "turn_context", "payload": ["turn_id": uuid7("2026-10-18T10:00:01Z"), "model": "gpt-5.5"]]),
            codexTokenCount("2026-10-18T10:00:02Z", last: first, total: first),
            codexTokenCount("2026-10-18T10:00:03Z", last: second, total: codexUsage(300, cached: 0, output: 30)),
            json(["timestamp": "2026-10-18T10:00:04Z", "type": "event_msg", "payload": ["type": "token_usage_record", "thread_id": thread, "response_id": "r1", "usage": first]]),
            json(["timestamp": "2026-10-18T10:00:05Z", "type": "event_msg", "payload": ["type": "token_usage_record", "thread_id": thread, "response_id": "r2", "usage": second]]),
        ])
        try FileManager.default.removeItem(at: home.root.appendingPathComponent("sessions/2026/10/18/rollout-x-\(thread).jsonl"))
        let both = await TranscriptIndex<CodexTranscripts>(root: home.root, cacheURL: nil).refresh()
        #expect(both.usage.map(\.tokens.total).sorted() == [110, 220])
    }

    private func codexMeta(_ id: String, _ time: String, tree: String? = nil, subagentOf parent: String? = nil, forkOf forked: String? = nil) -> String {
        var payload: [String: Any] = ["id": id, "session_id": tree ?? id, "timestamp": time]
        if let parent { payload["source"] = ["subagent": ["thread_spawn": ["parent_thread_id": parent]]] }
        if let forked { payload["forked_from_id"] = forked }
        return json(["timestamp": time, "type": "session_meta", "payload": payload])
    }

    private func codexTurn(_ time: String, _ id: String?, task: Bool = false) -> String {
        var payload: [String: Any] = task ? ["type": "task_started"] : ["model": "gpt-5.5"]
        if let id { payload["turn_id"] = id }
        return json(["timestamp": time, "type": task ? "event_msg" : "turn_context", "payload": payload])
    }

    @Test func codexSubagentTurnsThatDontDateThemselvesCount() async throws {
        // Codex 0.98 named a subagent's turns `rollout-5`, and its turn contexts had no ID. It replayed nothing.
        let home = try TempProjects()
        let parent = uuid7("2026-10-18T09:00:00Z", 1), thread = uuid7("2026-10-18T10:00:00Z", 2)
        let first = codexUsage(1000, cached: 0, output: 10), second = codexUsage(2000, cached: 1000, output: 20)
        try home.write("sessions/2026/10/18/rollout-2026-10-18T10-00-00-\(thread).jsonl", [
            codexMeta(thread, "2026-10-18T10:00:00Z", subagentOf: parent),
            codexTurn("2026-10-18T10:00:01Z", "rollout-5", task: true),
            codexTurn("2026-10-18T10:00:01Z", nil),
            codexTokenCount("2026-10-18T10:00:02Z", last: first, total: first),
            codexTokenCount("2026-10-18T10:00:03Z", last: second, total: codexUsage(3000, cached: 1000, output: 30)),
        ])
        let data = await TranscriptIndex<CodexTranscripts>(root: home.root, cacheURL: nil).refresh()
        #expect(data.usage.map(\.tokens.total).sorted() == [1010, 2020])
    }

    @Test func codexReplayInATurnThatDoesntDateItselfLandsOnItsParentsCount() async throws {
        let home = try TempProjects()
        let parent = uuid7("2026-10-17T10:00:00Z", 1), child = uuid7("2026-10-18T10:00:00Z", 2)
        let first = codexUsage(1000, cached: 0, output: 10), second = codexUsage(2000, cached: 1000, output: 20)
        let afterSecond = codexUsage(3000, cached: 1000, output: 30)
        let own = codexUsage(4000, cached: 3000, output: 40)
        try home.write("sessions/2026/10/17/rollout-2026-10-17T10-00-00-\(parent).jsonl", [
            codexMeta(parent, "2026-10-17T10:00:00Z"),
            codexTurn("2026-10-17T10:00:01Z", uuid7("2026-10-17T10:00:01Z")),
            codexTokenCount("2026-10-17T10:00:02Z", last: first, total: first),
            codexTokenCount("2026-10-17T10:00:03Z", last: second, total: afterSecond),
        ])
        // A subagent replays the parent's turn under `rollout-2`, and a fork under a UUIDv4, both stamped when
        // they were made, then each has a turn of its own.
        for (index, replayedTurn) in ["rollout-2", "816a6eab-d95e-4ccf-aec3-0e20073ab84a"].enumerated() {
            let id = index == 0 ? child : uuid7("2026-10-18T10:30:00Z", 3)
            try home.write("sessions/2026/10/18/rollout-2026-10-18T10-\(index)0-00-\(id).jsonl", [
                index == 0 ? codexMeta(id, "2026-10-18T10:00:00Z", tree: parent, subagentOf: parent)
                    : codexMeta(id, "2026-10-18T10:30:00Z", tree: parent, forkOf: parent),
                codexTurn("2026-10-18T10:00:00Z", replayedTurn, task: true),
                codexTokenCount("2026-10-18T10:00:00Z", last: first, total: first),
                codexTokenCount("2026-10-18T10:00:00Z", last: second, total: afterSecond),
                codexTurn("2026-10-18T10:40:00Z", uuid7("2026-10-18T10:40:00Z", UInt64(index))),
                codexTokenCount("2026-10-18T10:40:01Z", last: own, total: codexUsage(7000 + index, cached: 4000, output: 70)),
            ])
        }
        let data = await TranscriptIndex<CodexTranscripts>(root: home.root, cacheURL: nil).refresh()
        #expect(data.usage.map(\.tokens.total).sorted() == [1010, 2020, 4040, 4040])
        let stats = StatsBuilder.build(data, range: .all, now: now, clock: utc)
        let day = utc.day(of: Timestamp.parse("2026-10-17T12:00:00Z")!)
        #expect(stats.days[day]?.tokens == 3030)
    }

    @Test func codexSessionsWithTheSameFirstResponseBothCount() async throws {
        let home = try TempProjects()
        let usage = codexUsage(10520, cached: 4608, output: 20)
        for (index, start) in ["2026-10-18T10:00:00Z", "2026-10-18T10:30:00Z"].enumerated() {
            let id = uuid7(start, UInt64(index))
            try home.write("sessions/2026/10/18/rollout-\(index)-\(id).jsonl", [
                codexMeta(id, start),
                codexTurn(start, uuid7(start, 9)),
                codexTokenCount(start, last: usage, total: usage),
            ])
        }
        let data = await TranscriptIndex<CodexTranscripts>(root: home.root, cacheURL: nil).refresh()
        #expect(data.usage.map(\.tokens.total) == [10540, 10540])
    }

    @Test func codexCountSentAgainLaterIsntAnotherResponse() async throws {
        let home = try TempProjects()
        let thread = uuid7("2026-10-18T10:00:00Z")
        let first = codexUsage(100, cached: 0, output: 10), second = codexUsage(200, cached: 100, output: 20)
        try home.write("sessions/2026/10/18/rollout-\(thread).jsonl", [
            codexMeta(thread, "2026-10-18T10:00:00Z"),
            codexTurn("2026-10-18T10:00:01Z", uuid7("2026-10-18T10:00:01Z")),
            codexTokenCount("2026-10-18T10:00:02Z", last: first, total: first),
            codexTokenCount("2026-10-18T10:00:03Z", last: second, total: codexUsage(300, cached: 100, output: 30)),
            // An earlier snapshot, sent again: the running total after it carries on from the latest one.
            codexTokenCount("2026-10-18T10:00:04Z", last: first, total: first),
            codexTokenCount("2026-10-18T10:00:05Z", last: first, total: codexUsage(400, cached: 100, output: 40)),
        ])
        let data = await TranscriptIndex<CodexTranscripts>(root: home.root, cacheURL: nil).refresh()
        #expect(data.usage.map(\.tokens.total).sorted() == [110, 110, 220])
    }

    @Test func codexRolloutStampedAtItsStartIsDatedByItsTurns() async throws {
        // Codex Desktop can write a subagent's rollout out in one go, every line stamped when the thread started.
        let home = try TempProjects()
        let thread = uuid7("2026-10-15T10:00:00Z")
        let usage = codexUsage(1000, cached: 0, output: 10)
        try home.write("sessions/2026/10/15/rollout-\(thread).jsonl", [
            json(["timestamp": "2026-10-15T10:00:00Z", "type": "session_meta", "payload": ["id": thread, "timestamp": "2026-10-15T10:00:00Z", "thread_source": "subagent"]]),
            codexTurn("2026-10-15T10:00:00Z", uuid7("2026-10-17T09:00:00Z")),
            codexTurn("2026-10-15T10:00:00Z", "rollout-4", task: true),
            codexTokenCount("2026-10-15T10:00:00Z", last: usage, total: usage),
        ])
        let data = await TranscriptIndex<CodexTranscripts>(root: home.root, cacheURL: nil).refresh()
        let stats = StatsBuilder.build(data, range: .all, now: now, clock: utc)
        #expect(stats.days[utc.day(of: Timestamp.parse("2026-10-17T09:00:00Z")!)]?.tokens == 1010)
    }

    @Test func codexHistoryRewrittenDownToItsCompactionsStillCounts() async throws {
        // Codex Desktop can leave only the compaction markers of a thread's early history, and the first count left
        // starts from the total they replaced. A subagent's first count starts from its parent's, which isn't its own.
        let home = try TempProjects()
        let thread = uuid7("2026-10-16T10:00:00Z", 1), child = uuid7("2026-10-17T12:00:00Z", 2)
        for (index, (id, meta)) in [(thread, codexMeta(thread, "2026-10-16T10:00:00Z")),
                                    (child, codexMeta(child, "2026-10-17T12:00:00Z", tree: thread, subagentOf: thread))].enumerated() {
            let own = codexUsage(1000 * (index + 1), cached: 0, output: 10)
            try home.write("sessions/2026/10/16/rollout-\(id).jsonl", [
                meta,
                json(["timestamp": "2026-10-16T12:00:00Z", "type": "compacted", "payload": ["message": ""]]),
                json(["timestamp": "2026-10-17T12:00:00Z", "type": "compacted", "payload": ["message": ""]]),
                codexTokenCount("2026-10-17T12:30:00Z", last: own, total: codexUsage(300_000 + 1000 * (index + 1), cached: 200_000, output: 1010)),
                codexTurn("2026-10-17T12:30:01Z", uuid7("2026-10-17T12:30:01Z")),
            ])
        }
        let data = await TranscriptIndex<CodexTranscripts>(root: home.root, cacheURL: nil).refresh()
        let stats = StatsBuilder.build(data, range: .all, now: now, clock: utc)
        #expect(stats.totalTokens == 1010 + 301_000 + 2010)
        #expect(stats.days[utc.day(of: Timestamp.parse("2026-10-16T12:00:00Z")!)]?.tokens == 150_500)
        #expect(stats.models.map(\.name) == ["GPT-5.5"])
    }

    @Test func everyOtherCodexHomeIsReadOnce() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("usagegraphs-home-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: home) }
        for folder in [".codex/sessions/2026/10/18", ".codex-work/sessions/2026/10/18", ".config/codex/archived_sessions", ".codexbar/sessions", ".codex-empty"] {
            try fm.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: home.appendingPathComponent(".codex-link"), withDestinationURL: home.appendingPathComponent(".codex"))
        let root = home.appendingPathComponent(".codex")
        let others = CodexTranscripts.otherHomes(of: root, home: home, remembered: [])
        #expect(others == [".config/codex", ".codex-work"].map { home.appendingPathComponent($0) })

        // A rollout copied into another home is the same rollout.
        for folder in [".codex/sessions/2026/10/18", ".codex-work/sessions/2026/10/18"] {
            try Data("{}\n".utf8).write(to: home.appendingPathComponent(folder + "/rollout-a.jsonl"))
        }
        try Data("{}\n".utf8).write(to: home.appendingPathComponent(".config/codex/archived_sessions/rollout-b.jsonl"))
        let found = CodexTranscripts.discover(in: root, others: others)
        #expect(Set(found.keys) == ["rollout-a.jsonl", "rollout-b.jsonl"])
        #expect(found["rollout-a.jsonl"]?.path.hasPrefix(root.path) == true)
    }

    /// Forty `token_count` events compressed by `zstd -19`, which uses every kind of block the decoder has.
    static let compressedRollout = Data(base64Encoded: "KLUv/WQMMjUSAPbfThpQVdrDohJ/hBjFB4qdmSZoZXf3HoBQUSUjmGMAPAA9AI/kQYGN8zQoGMNjkaCADQmHgTggUMD2B6himUQazuJQsRieyuEhUUQaKICeiEWCMEQch+TRDFDiIHlkDhMUQIsKxPBEnIuDBsiZZB4UQAUPfMJe4AuyXGiAJpDDU3EgjQdpAk8+M1vXqq2qcjNd//OI/l2+f3j2U3LKSnPa9a6/5VW1Pr2smU5UvBPR6PSNd768tM/MZma2VVXV7wMeh6qvPJpmJi6WJSIabcO7y2NqnZnZGpZV1fFW9b/udZvLLienu1JKz+vT7poZflU1bWnXzPS6noiIiD7e3S17r/pSSrf/NO2urc26qprmZ6ZmppMtExHxMCHe3Z2eeGa2uIVWVfnNdPVfMe8+m21oina2lFKm9KXdXVy11YDRqCF8rHYK6pHpoKUgGcYiGAQQCITghAAhOCFYITghCCYEXVjwAUZyZTiSKj/FFEFxu2Ag4bjkcWCTQDGCTV58Ewnk4mWBRYpuBJu88lwkkPd1QShFPJ0ENnnxTSSQ41fBTVK6FCjy8Vo0ksVfAotUVClQ5OO1aCSLvwQWqTrDgKl4L2jQSAaPCm6S6EOgyBfLRQI5fhXcJNGHQJGP16KRrPwssEjRjWCTeVVJXvTggOHHjdKp3cBlKKqAXAZ8MEk54DA+XwGssdMBxBo/nwEO4/MVwBo7HUAUuRgCYLbB5vCESHLdYQFQvVvpJEXfESYAidz3y4mNgdem01s+AWT6J5CvSpNVA95Z1Tg=")!

    @Test func compressedRolloutsAreReadWithTheBuiltInDecoder() async throws {
        let home = try TempProjects()
        let compressed = Self.compressedRollout
        let url = home.root.appendingPathComponent("sessions/2026/10/18/rollout-2026-10-18T10-00-00-x.jsonl.zst")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try compressed.write(to: url)
        let data = await TranscriptIndex<CodexTranscripts>(root: home.root, cacheURL: nil).refresh()
        #expect(data.usage.count == 40)
        #expect(data.usage.reduce(0) { $0 + $1.tokens.total } == 41_960)
    }

    @Test func anArchiveThatCouldntBeOpenedIsReadOnceItCan() async throws {
        let home = try TempProjects()
        let url = home.root.appendingPathComponent("sessions/2026/10/18/rollout-2026-10-18T10-00-00-x.jsonl.zst")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.compressedRollout.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        let index = TranscriptIndex<CodexTranscripts>(root: home.root, cacheURL: nil)
        #expect(await index.refresh().usage.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        #expect(await index.refresh().usage.count == 40)
    }

    @Test func anArchiveThatCantBeReadIsntTakenForDamaged() throws {
        // A folder named like an archive opens but fails to read, as a file on a failing disk can.
        let home = try TempProjects()
        let folder = home.root.appendingPathComponent("rollout-x.jsonl.zst")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var record = FileRecord(isSubagent: false)
        #expect(TranscriptReader.read(path: folder.path, into: &record, ingest: CodexTranscripts.ingest) == .unreadable)
    }

    @Test func truncatedZstdIsAcceptedAsComplete() throws {
        let home = try TempProjects()
        let line = Data((codexTokenCount("2026-10-18T10:00:00Z", last: codexUsage(100, cached: 0, output: 10), total: codexUsage(100, cached: 0, output: 10)) + "\n").utf8)
        let blockHeader = UInt32(line.count << 3) | 1
        let header: [UInt8] = [
            0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00,
            UInt8(blockHeader & 0xFF), UInt8((blockHeader >> 8) & 0xFF), UInt8((blockHeader >> 16) & 0xFF),
        ]
        let frame = Data(header) + line

        let validURL = home.root.appendingPathComponent("valid.jsonl.zst")
        try frame.write(to: validURL)
        var validRecord = FileRecord(isSubagent: false)
        validRecord.size = UInt64(frame.count)
        #expect(TranscriptReader.read(path: validURL.path, into: &validRecord, ingest: CodexTranscripts.ingest) == .read)
        #expect(validRecord.usage.count == 1)
        #expect(validRecord.offset == validRecord.size)

        let truncated = frame.dropLast(6)
        let truncatedURL = home.root.appendingPathComponent("truncated.jsonl.zst")
        try truncated.write(to: truncatedURL)
        var record = FileRecord(isSubagent: false)
        record.size = UInt64(truncated.count)
        #expect(TranscriptReader.read(path: truncatedURL.path, into: &record) { _, _, _, _ in true } == .damaged)
        #expect(record.offset == 0)
    }

    // MARK: Pi

    @Test func piCountsForkCopiesOnceAndCompactions() async throws {
        let home = try TempProjects()
        func assistant(_ id: String, _ time: String, input: Int) -> String {
            json(["type": "message", "id": id, "parentId": "x", "timestamp": time,
                  "message": ["role": "assistant", "model": "gpt-5.6", "timestamp": Timestamp.parse(time)! * 1000,
                              "usage": ["input": input, "output": 10, "cacheRead": 100, "cacheWrite": 0, "reasoning": 5, "totalTokens": input + 110]]])
        }
        let user = json(["type": "message", "id": "u1", "timestamp": "2026-10-18T10:00:01Z", "message": ["role": "user", "content": "hi"]])
        try home.write("--Users-me-app--/2026-10-18T10-00-00_a.jsonl", [
            json(["type": "session", "id": "a", "timestamp": "2026-10-18T10:00:00Z"]),
            user,
            assistant("a1", "2026-10-18T10:00:02Z", input: 1000),
        ])
        try home.write("--Users-me-app--/2026-10-18T11-00-00_b.jsonl", [
            json(["type": "session", "id": "b", "timestamp": "2026-10-18T11:00:00Z", "parentSession": "a"]),
            user,
            assistant("a1", "2026-10-18T10:00:02Z", input: 1000),
            json(["type": "message", "id": "u2", "timestamp": "2026-10-18T11:00:01Z", "message": ["role": "user", "content": "more"]]),
            json(["type": "compaction", "id": "c1", "timestamp": "2026-10-18T11:00:05Z", "details": ["modelId": "gpt-5.6"],
                  "usage": ["input": 300, "output": 20, "cacheRead": 0, "cacheWrite": 0, "totalTokens": 320]]),
        ])
        let data = await TranscriptIndex<PiTranscripts>(root: home.root, cacheURL: nil).refresh()
        let stats = StatsBuilder.build(data, range: .all, now: now, clock: utc)
        // The fork carries the whole original plus more, so as with Claude Code's continued sessions it's
        // one conversation; its copied history counts once.
        #expect(stats.sessions == 1)
        #expect(stats.messages == 3)
        #expect(stats.totalTokens == 1110 + 320)
    }

    @Test func piCountsStandaloneUsageEntriesOnce() async throws {
        let home = try TempProjects()
        let warm = json(["type": "usage", "id": "warm1", "parentId": NSNull(), "timestamp": "2026-10-18T10:00:01Z",
                         "kind": "cache_warm", "provider": "anthropic", "model": "claude-sonnet-5",
                         "usage": ["input": 0, "output": 0, "cacheRead": 50_000, "cacheWrite": 0, "totalTokens": 50_000, "cost": ["total": 0.015]]])
        try home.write("--Users-me-app--/2026-10-18T10-00-00_a.jsonl", [
            json(["type": "session", "id": "a", "timestamp": "2026-10-18T10:00:00Z"]),
            warm,
        ])
        try home.write("--Users-me-app--/2026-10-18T11-00-00_b.jsonl", [
            json(["type": "session", "id": "b", "timestamp": "2026-10-18T11:00:00Z", "parentSession": "a"]),
            warm,
        ])
        let data = await TranscriptIndex<PiTranscripts>(root: home.root, cacheURL: nil).refresh()
        let stats = StatsBuilder.build(data, range: .all, now: now, clock: utc)
        #expect(stats.totalTokens == 50_000)
        #expect(abs(stats.cost - 0.015) < 1e-9)
        #expect(stats.messages == 0)
        #expect(stats.models.map(\.name) == ["Sonnet 5"])
    }

    @Test func piExplicitSessionFolderReadsTopLevelFiles() async throws {
        defer {
            unsetenv("PI_CODING_AGENT_SESSION_DIR")
            UserDefaults.standard.removeObject(forKey: "environmentFolders.PI_CODING_AGENT_SESSION_DIR")
        }
        let explicit = try TempProjects()
        let defaultLayout = try TempProjects()
        let line = json(["type": "message", "id": "a1", "timestamp": "2026-10-18T10:00:02Z",
                         "message": ["role": "assistant", "model": "gpt-5.6", "timestamp": Timestamp.parse("2026-10-18T10:00:02Z")! * 1000,
                                     "usage": ["input": 1000, "output": 100, "cacheRead": 0, "cacheWrite": 0]]])
        try explicit.write("s.jsonl", [line])
        try defaultLayout.write("s.jsonl", [line])
        try defaultLayout.write("nested/n.jsonl", [line])

        setenv("PI_CODING_AGENT_SESSION_DIR", explicit.root.path, 1)
        let current = await TranscriptIndex<PiTranscripts>(root: PiTranscripts.defaultRoot, cacheURL: nil).refresh()
        #expect(current.usage.reduce(0) { $0 + $1.tokens.total } == 1100)

        // Still recognized after the environment variable is gone.
        unsetenv("PI_CODING_AGENT_SESSION_DIR")
        let remembered = await TranscriptIndex<PiTranscripts>(root: explicit.root, cacheURL: nil).refresh()
        #expect(remembered.usage.reduce(0) { $0 + $1.tokens.total } == 1100)

        // The default sessions folder only reads one level down.
        let defaultData = await TranscriptIndex<PiTranscripts>(root: defaultLayout.root, cacheURL: nil).refresh()
        #expect(defaultData.transcriptCount == 1)
    }

    // MARK: Grok

    @Test func grokSplitsCachedInputAndCountsPrompts() async throws {
        let home = try TempProjects()
        func update(_ update: [String: Any], at ms: Double) -> String {
            json(["timestamp": ms / 1000, "method": "_x.ai/session/update",
                  "params": ["sessionId": "s1", "update": update, "_meta": ["agentTimestampMs": ms]]])
        }
        let start = Timestamp.parse("2026-10-18T10:00:00Z")! * 1000
        let usage: [String: Any] = ["inputTokens": 1000, "outputTokens": 50, "cachedReadTokens": 800, "cacheCreationTokens": 0, "reasoningTokens": 40, "modelCalls": 2]
        try home.write("%2FUsers%2Fme/s1/updates.jsonl", [
            update(["sessionUpdate": "user_message_chunk", "_meta": ["promptIndex": 0]], at: start),
            update(["sessionUpdate": "user_message_chunk", "_meta": ["promptIndex": 0]], at: start + 1),
            update(["sessionUpdate": "agent_message_chunk"], at: start + 2),
            update(["sessionUpdate": "turn_completed", "prompt_id": "p1", "usage": usage.merging(["modelUsage": ["grok-4.7-build": usage]]) { a, _ in a }], at: start + 3),
        ])
        let data = await TranscriptIndex<GrokTranscripts>(root: home.root, cacheURL: nil).refresh()
        let stats = StatsBuilder.build(data, range: .all, now: now, clock: utc)
        #expect(stats.sessions == 1)
        #expect(stats.messages == 3)
        #expect(stats.models.first?.tokens == TokenCounts(input: 200, output: 50, cacheRead: 800))
    }

    @Test func grokSkipsSubagentSessions() async throws {
        let home = try TempProjects()
        let start = Timestamp.parse("2026-10-18T10:00:00Z")! * 1000
        func turn(_ session: String, prompt: String, input: Int, output: Int) -> [String] {
            let usage: [String: Any] = ["inputTokens": input, "outputTokens": output, "cachedReadTokens": 0, "cacheCreationTokens": 0, "modelCalls": 1]
            return [
                json(["timestamp": start / 1000, "params": ["sessionId": session, "_meta": ["agentTimestampMs": start],
                                                             "update": ["sessionUpdate": "user_message_chunk", "_meta": ["promptIndex": 0]]]]),
                json(["timestamp": (start + 1) / 1000, "params": ["sessionId": session, "_meta": ["agentTimestampMs": start + 1],
                                                                   "update": ["sessionUpdate": "turn_completed", "prompt_id": prompt,
                                                                              "usage": ["modelUsage": ["grok-4.7-build": usage]]]]]),
            ]
        }
        try home.write("project/parent/updates.jsonl", turn("parent", prompt: "p1", input: 1000, output: 100))
        try home.write("project/child/updates.jsonl", turn("child", prompt: "p2", input: 500, output: 50))
        try home.write("project/child/summary.json", [json(["id": "child", "parent_session_id": "parent", "session_kind": "subagent"])])

        let index = TranscriptIndex<GrokTranscripts>(root: home.root, cacheURL: nil)
        let subagentStats = StatsBuilder.build(await index.refresh(), range: .all, now: now, clock: utc)
        #expect(subagentStats.sessions == 1)
        #expect(subagentStats.messages == 2)
        #expect(subagentStats.totalTokens == 1100)

        try home.write("project/child/summary.json", [json(["id": "child", "parent_session_id": "parent", "session_kind": "fork"])])
        let forkStats = StatsBuilder.build(await index.refresh(), range: .all, now: now, clock: utc)
        #expect(forkStats.sessions == 2)
        #expect(forkStats.messages == 4)
        #expect(forkStats.totalTokens == 1650)

        try home.write("project/child/summary.json", [json(["id": "child", "parent_session_id": "parent", "session_kind": "subagent"])])
        let revertedStats = StatsBuilder.build(await index.refresh(), range: .all, now: now, clock: utc)
        #expect(revertedStats.sessions == 1)
        #expect(revertedStats.messages == 2)
        #expect(revertedStats.totalTokens == 1100)
    }

    @Test func grokReadsOnlyWhatAnActiveSessionAppended() async throws {
        let home = try TempProjects()
        let start = Timestamp.parse("2026-10-18T10:00:00Z")! * 1000
        func turn(_ prompt: String, at offset: Double) -> String {
            let usage: [String: Any] = ["inputTokens": 1000, "outputTokens": 100, "cachedReadTokens": 0, "cacheCreationTokens": 0, "modelCalls": 1]
            return json(["timestamp": (start + offset) / 1000, "params": ["sessionId": "s", "_meta": ["agentTimestampMs": start + offset],
                                                                          "update": ["sessionUpdate": "turn_completed", "prompt_id": prompt,
                                                                                     "usage": ["modelUsage": ["grok-4.7-build": usage]]]]])
        }
        try home.write("project/s/updates.jsonl", [turn("p1", at: 0)])
        try home.write("project/s/summary.json", [json(["id": "s", "session_kind": "main", "num_messages": 1])])
        let index = TranscriptIndex<GrokTranscripts>(root: home.root, cacheURL: nil)
        _ = await index.refresh()

        let appended = turn("p2", at: 60_000) + "\n"
        try home.append("project/s/updates.jsonl", appended)
        try home.write("project/s/summary.json", [json(["id": "s", "session_kind": "main", "num_messages": 2])])
        let read = Mutex<Int64>(0)
        let data = await index.refresh { progress in read.withLock { $0 = max($0, progress.bytesTotal) } }
        #expect(read.withLock { $0 } == Int64(appended.utf8.count))
        #expect(StatsBuilder.build(data, range: .all, now: now, clock: utc).totalTokens == 2200)
    }

    // MARK: Muse

    @Test func museRepeatedTurnCompletion() {
        var record = FileRecord(isSubagent: false)
        for (i, type) in ["token-usage", "turn_completed", "turn.completed", "TURN-COMPLETE"].enumerated() {
            var line = json([
                "id": "event-\(i)", "type": type, "turnId": "turn1",
                "timestamp": "2026-10-18T10:00:00Z", "modelId": "muse-model",
                "promptTokens": 100, "usage": ["outputTokens": 10],
            ])
            line.withUTF8 { bytes in
                #expect(MuseTranscripts.ingest(UnsafeRawBufferPointer(bytes), lineOffset: UInt64(i * 200), pathHash: 77, into: &record))
            }
        }
        #expect(record.usage.count == 1)
        #expect(record.usage.values.reduce(Int64(0)) { $0 + $1.tokens.total } == 110)
        #expect(record.messages.count == 2)
    }

    // MARK: OpenCode

    @Test func openCodeReasoningIsAddedOnlyWhenSeparate() {
        typealias Database = OpenCodeSource.Database
        // Newer builds: reasoning beside output, and the total says so.
        #expect(Database.tokens(input: 10, output: 5, reasoning: 3, cacheRead: 100, cacheWrite: 0, total: 118, provider: "openai", reasoningAlwaysSeparate: false)?.output == 8)
        // Older OpenAI-style builds: reasoning already inside output.
        #expect(Database.tokens(input: 10, output: 5, reasoning: 3, cacheRead: 100, cacheWrite: 0, total: 115, provider: "openai", reasoningAlwaysSeparate: false)?.output == 5)
        // No total recorded: Google kept it separate.
        #expect(Database.tokens(input: 10, output: 5, reasoning: 3, cacheRead: 0, cacheWrite: 0, total: nil, provider: "google", reasoningAlwaysSeparate: false)?.output == 8)
        #expect(Database.tokens(input: 10, output: 5, reasoning: 3, cacheRead: 0, cacheWrite: 0, total: nil, provider: "openai", reasoningAlwaysSeparate: false)?.output == 5)
        // Some providers' output is recorded net of reasoning, below zero; with reasoning added it's the reply.
        let net = Database.tokens(input: 20577, output: -185, reasoning: 1849, cacheRead: 5376, cacheWrite: 0, total: 27617,
                                  provider: "opencode-go", reasoningAlwaysSeparate: false)
        #expect(net == TokenCounts(input: 20577, output: 1664, cacheRead: 5376))
        // Never below zero, and only output may be.
        #expect(Database.tokens(input: 10, output: -5, reasoning: 0, cacheRead: 0, cacheWrite: 0, total: nil, provider: "openai", reasoningAlwaysSeparate: false)?.output == 0)
        #expect(Database.tokens(input: -10, output: 5, reasoning: 0, cacheRead: 0, cacheWrite: 0, total: nil, provider: "openai", reasoningAlwaysSeparate: false) == nil)
    }

    @Test func corruptNumbersAreSkippedWithoutTrapping() async throws {
        let home = try TempProjects()
        var db: OpaquePointer?
        #expect(sqlite3_open(home.root.appendingPathComponent("opencode.db").path, &db) == SQLITE_OK)
        func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        run("CREATE TABLE session (id TEXT, parent_id TEXT, time_created INTEGER)")
        run("CREATE TABLE message (id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT)")
        run("INSERT INTO session VALUES ('s', NULL, 1792317600000)")
        for (id, data) in [
            ("a", #"{"role":"assistant","modelID":"gpt-5","tokens":{"input":100,"output":10}}"#),
            ("overflow", #"{"role":"assistant","modelID":"gpt-5","tokens":{"input":9223372036854775807,"output":1}}"#),
            ("b", #"{"role":"assistant","modelID":"gpt-5","tokens":{"input":200,"output":20}}"#),
        ] {
            run("INSERT INTO message VALUES ('\(id)', 's', 1792317601000, 1792317601000, '\(data)')")
        }
        sqlite3_close(db)

        let openCode = await OpenCodeSource(root: home.root).refresh()
        #expect(openCode.usage.count == 2)
        #expect(openCode.usage.reduce(0) { $0 + $1.tokens.total } == 330)

        let start = Timestamp.parse("2026-10-18T10:00:00Z")! * 1000
        try home.write("%2FUsers%2Fme/s1/updates.jsonl", [
            #"{"params":{"sessionId":"s1","_meta":{"agentTimestampMs":\#(start)},"update":{"sessionUpdate":"user_message_chunk","_meta":{"promptIndex":0}}}}"#,
            #"{"params":{"sessionId":"s1","_meta":{"agentTimestampMs":1e300},"update":{"sessionUpdate":"user_message_chunk","_meta":{"promptIndex":1}}}}"#,
            #"{"params":{"sessionId":"s1","_meta":{"agentTimestampMs":\#(start + 1)},"update":{"sessionUpdate":"turn_completed","prompt_id":"bad","usage":{"inputTokens":10,"outputTokens":5,"modelCalls":20000}}}}"#,
            #"{"params":{"sessionId":"s1","_meta":{"agentTimestampMs":\#(start + 2)},"update":{"sessionUpdate":"turn_completed","prompt_id":"ok","usage":{"inputTokens":100,"outputTokens":10,"modelCalls":1}}}}"#,
        ])
        let grok = await TranscriptIndex<GrokTranscripts>(root: home.root, cacheURL: nil).refresh()
        #expect(grok.usage.count == 1)
        #expect(grok.usage.first?.tokens == TokenCounts(input: 100, output: 10))
        #expect(grok.messageBuckets.values.reduce(0, +) == 2)
    }

    @Test func lockedSQLiteReadIsNeverRetriedAfterUnlock() async throws {
        let home = try TempProjects()
        let path = home.root.appendingPathComponent("opencode.db").path
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        run("PRAGMA journal_mode=WAL")
        run("CREATE TABLE session (id TEXT, parent_id TEXT, time_created INTEGER)")
        run("CREATE TABLE message (id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT)")
        run("INSERT INTO session VALUES ('s', NULL, 1792317600000)")
        run(#"INSERT INTO message VALUES ('a', 's', 1792317601000, 1792317601000, '{"role":"assistant","modelID":"gpt-5","tokens":{"input":100}}')"#)
        let before = DatabaseStamp(path: path)
        run("PRAGMA locking_mode=EXCLUSIVE")
        run("BEGIN EXCLUSIVE")
        let source = OpenCodeSource(root: home.root)
        let locked = await source.refresh()
        run("COMMIT")
        run("PRAGMA locking_mode=NORMAL")
        run("SELECT count(*) FROM session")
        let after = DatabaseStamp(path: path)
        let unlocked = await source.refresh()
        #expect(before == after)
        #expect(locked.usage.isEmpty)
        #expect(unlocked.usage.count == 1)
    }

    @Test func openCodeMalformedRowAbortsFollowingHistory() async throws {
        let home = try TempProjects()
        let path = home.root.appendingPathComponent("opencode.db").path
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        run("CREATE TABLE session (id TEXT, parent_id TEXT, time_created INTEGER)")
        run("CREATE TABLE message (id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT)")
        run("INSERT INTO session VALUES ('s', NULL, 1792317600000)")
        for (id, json) in [
            ("a", #"{"role":"assistant","modelID":"gpt-5","tokens":{"input":100,"output":10}}"#),
            ("bad", #"{"role":"assistant","#),
            ("b", #"{"role":"assistant","modelID":"gpt-5","tokens":{"input":200,"output":20}}"#),
        ] {
            run("INSERT INTO message VALUES ('\(id)', 's', 1792317601000, 1792317601000, '\(json)')")
        }
        let source = OpenCodeSource(root: home.root)
        let first = await source.refresh()
        let second = await source.refresh()
        #expect(first.usage.count == 2)
        #expect(second.usage.count == 2)
    }

    @Test func anOpenCodeRowStampedAheadDoesntHideTheNextOnes() async throws {
        let home = try TempProjects()
        let path = home.root.appendingPathComponent("opencode.db").path
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func message(_ id: String, at time: Int64) -> String {
            #"INSERT INTO message VALUES ('\#(id)', 's', \#(time), \#(time), '{"role":"assistant","modelID":"gpt-5","tokens":{"input":100,"output":10}}')"#
        }
        run("CREATE TABLE session (id TEXT, parent_id TEXT, time_created INTEGER)")
        run("CREATE TABLE message (id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT)")
        run("INSERT INTO session VALUES ('s', NULL, \(now - 60_000))")
        // Written while the clock was an hour ahead, before it was set right.
        run(message("ahead", at: now + 3_600_000))
        let source = OpenCodeSource(root: home.root, databaseOverride: nil)
        #expect(await source.refresh().usage.count == 1)
        run(message("after", at: now))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: path)
        #expect(await source.refresh().usage.count == 2)
    }

    @Test func openCodeResolvesRelativeDatabaseOverrideAndIgnoresMemory() async throws {
        let home = try TempProjects()
        let other = try TempProjects()
        func writeDatabase(at url: URL, input: Int) {
            var db: OpaquePointer?
            #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
            run("CREATE TABLE session (id TEXT, parent_id TEXT, time_created INTEGER)")
            run("CREATE TABLE message (id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT)")
            run("INSERT INTO session VALUES ('s', NULL, 1792317600000)")
            run(#"INSERT INTO message VALUES ('m', 's', 1792317601000, 1792317601000, '{"role":"assistant","modelID":"gpt-5","tokens":{"input":\#(input),"output":10}}')"#)
        }
        writeDatabase(at: home.root.appendingPathComponent("custom.db"), input: 100)
        writeDatabase(at: other.root.appendingPathComponent("abs.db"), input: 200)
        writeDatabase(at: home.root.appendingPathComponent(":memory:"), input: 900)

        let relative = await OpenCodeSource(root: home.root, databaseOverride: "custom.db").refresh()
        #expect(relative.usage.reduce(0) { $0 + $1.tokens.total } == 110)

        let absolute = await OpenCodeSource(root: home.root, databaseOverride: other.root.appendingPathComponent("abs.db").path).refresh()
        #expect(absolute.usage.reduce(0) { $0 + $1.tokens.total } == 210)

        let memory = await OpenCodeSource(root: home.root, databaseOverride: ":memory:").refresh()
        #expect(memory.usage.isEmpty)
    }

    @Test func protobufFieldsAndTimestamps() throws {
        // field 1 (message) { field 1: 1792323955, field 2: 500_000_000 }, field 2: varint 150, field 3: "hi"
        let bytes: [UInt8] = [0x0A, 0x0C, 0x08, 0xF3, 0xE2, 0xD2, 0xD6, 0x06, 0x10, 0x80, 0xCA, 0xB5, 0xEE, 0x01, 0x10, 0x96, 0x01, 0x1A, 0x02, 0x68, 0x69]
        let message = try #require(ProtoMessage(Data(bytes)))
        #expect(message.int(2) == 150)
        #expect(message.string(3) == "hi")
        let time = try #require(message.message(1)?.timestamp)
        #expect(abs(time - 1_792_323_955.5) < 0.001)
    }

    @Test func antigravityBackupSelectsArbitraryUsage() async throws {
        func varint(_ value: UInt64) -> [UInt8] {
            var value = value
            var result: [UInt8] = []
            repeat {
                var byte = UInt8(value & 127)
                value >>= 7
                if value != 0 { byte |= 128 }
                result.append(byte)
            } while value != 0
            return result
        }
        func bytes(_ number: Int, _ content: [UInt8]) -> [UInt8] {
            varint(UInt64(number * 8 + 2)) + varint(UInt64(content.count)) + content
        }
        func number(_ field: Int, _ value: UInt64) -> [UInt8] {
            varint(UInt64(field * 8)) + varint(value)
        }
        func hex(_ value: [UInt8]) -> String { Data(value).hexString }

        let home = try TempProjects()
        var roots: [URL] = []
        for (name, output) in [("live", 100), ("backup", 10)] {
            let folder = home.root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("conversations"), withIntermediateDirectories: true)
            roots.append(folder)
            var db: OpaquePointer?
            #expect(sqlite3_open(folder.appendingPathComponent("conversations/c1.db").path, &db) == SQLITE_OK)
            func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
            run("CREATE TABLE steps (idx INTEGER, step_type INTEGER, metadata BLOB)")
            run("CREATE TABLE gen_metadata (idx INTEGER, data BLOB)")
            run("INSERT INTO steps VALUES (0, 15, X'\(hex(bytes(1, number(1, 1792317600))))')")
            let counts = number(2, 1000) + number(3, UInt64(output)) + bytes(11, Array("response1".utf8))
            let generation = bytes(4, counts) + bytes(19, Array("gemini-3-pro".utf8))
            run("INSERT INTO gen_metadata VALUES (0, X'\(hex(bytes(1, generation)))')")
            sqlite3_close(db)
        }
        var seen: Set<Int64> = []
        let source = AntigravitySource(roots: roots)
        for phase in 0..<2 {
            for (index, root) in roots.enumerated() {
                let output = index == phase ? 100 : 10
                let counts = number(2, 1000) + number(3, UInt64(output)) + bytes(11, Array("response1".utf8))
                let generation = bytes(4, counts) + bytes(19, Array("gemini-3-pro".utf8))
                var db: OpaquePointer?
                #expect(sqlite3_open(root.appendingPathComponent("conversations/c1.db").path, &db) == SQLITE_OK)
                #expect(sqlite3_exec(db, "UPDATE gen_metadata SET data = X'\(hex(bytes(1, generation)))'", nil, nil, nil) == SQLITE_OK)
                sqlite3_close(db)
            }
            let data = await source.refresh()
            if let output = data.usage.first?.tokens.output { seen.insert(output) }
        }
        #expect(seen == [100])
    }

    @Test func antigravityReadsACPTimestampFallbacksAndRetries() async throws {
        func varint(_ value: UInt64) -> [UInt8] {
            var value = value
            var result: [UInt8] = []
            repeat {
                var byte = UInt8(value & 127)
                value >>= 7
                if value != 0 { byte |= 128 }
                result.append(byte)
            } while value != 0
            return result
        }
        func bytes(_ number: Int, _ content: [UInt8]) -> [UInt8] {
            varint(UInt64(number * 8 + 2)) + varint(UInt64(content.count)) + content
        }
        func number(_ field: Int, _ value: UInt64) -> [UInt8] {
            varint(UInt64(field * 8)) + varint(value)
        }
        func hex(_ value: [UInt8]) -> String { Data(value).hexString }

        #expect(AntigravitySource.defaultRoots.contains { $0.path.hasSuffix("/.gemini/antigravity-acp") })

        let home = try TempProjects()
        let acp = home.root.appendingPathComponent(".gemini/antigravity-acp")
        let conversations = acp.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
        let validTime = number(1, 1_792_317_600)
        let sentinelTime = number(1, .max)

        // Conversation 1: no `steps` table, sentinel timestamp on the generation, valid trajectory time.
        var db1: OpaquePointer?
        #expect(sqlite3_open(conversations.appendingPathComponent("c1.db").path, &db1) == SQLITE_OK)
        func run1(_ sql: String) { #expect(sqlite3_exec(db1, sql, nil, nil, nil) == SQLITE_OK) }
        run1("CREATE TABLE gen_metadata (idx INTEGER, data BLOB)")
        run1("CREATE TABLE trajectory_metadata_blob (id TEXT, data BLOB)")
        run1("INSERT INTO trajectory_metadata_blob VALUES ('main', X'\(hex(bytes(2, validTime)))')")
        let gen1Counts = number(2, 100) + number(3, 10) + bytes(11, Array("resp-1".utf8))
        let gen1 = bytes(4, gen1Counts) + bytes(9, bytes(4, sentinelTime)) + bytes(19, Array("gemini-3-pro".utf8))
        run1("INSERT INTO gen_metadata VALUES (0, X'\(hex(bytes(1, gen1)))')")
        sqlite3_close(db1)

        // Conversation 2: step timestamp in field 8, retries in model field 17 and step field 28, plus a generation with no matching step.
        var db2: OpaquePointer?
        #expect(sqlite3_open(conversations.appendingPathComponent("c2.db").path, &db2) == SQLITE_OK)
        func run2(_ sql: String) { #expect(sqlite3_exec(db2, sql, nil, nil, nil) == SQLITE_OK) }
        run2("CREATE TABLE steps (idx INTEGER, step_type INTEGER, metadata BLOB)")
        run2("CREATE TABLE gen_metadata (idx INTEGER, data BLOB)")
        run2("CREATE TABLE trajectory_metadata_blob (id TEXT, data BLOB)")
        run2("INSERT INTO trajectory_metadata_blob VALUES ('main', X'\(hex(bytes(2, validTime)))')")
        let retryByResponse = number(2, 50) + number(3, 5) + bytes(11, Array("retry-resp".utf8))
        let retryByMessage = number(2, 20) + number(3, 2) + bytes(7, Array("retry-msg".utf8))
        let stepMeta = bytes(8, validTime) + bytes(28, bytes(2, retryByResponse)) + bytes(28, bytes(2, retryByMessage))
        run2("INSERT INTO steps VALUES (0, 15, X'\(hex(stepMeta))')")
        let gen2aCounts = number(2, 200) + number(3, 20) + bytes(11, Array("resp-2a".utf8))
        let gen2a = bytes(4, gen2aCounts) + bytes(17, bytes(2, retryByResponse)) + bytes(17, bytes(2, retryByMessage)) + bytes(19, Array("gemini-3-pro".utf8))
        let gen2bCounts = number(2, 30) + number(3, 3) + bytes(11, Array("resp-2b".utf8))
        let gen2b = bytes(4, gen2bCounts) + bytes(19, Array("gemini-3-pro".utf8))
        run2("INSERT INTO gen_metadata VALUES (0, X'\(hex(bytes(1, gen2a)))'), (1, X'\(hex(bytes(1, gen2b)))')")
        sqlite3_close(db2)

        let data = await AntigravitySource(roots: [acp]).refresh()
        let stats = StatsBuilder.build(data, range: .all, now: now, clock: utc)
        #expect(stats.sessions == 2)
        #expect(stats.totalTokens == 110 + 220 + 55 + 22 + 33)

        let t3ACP = home.root.appendingPathComponent(".t3/userdata/providers/antigravity/profile-1/antigravity-acp")
        try FileManager.default.createDirectory(at: t3ACP, withIntermediateDirectories: true)
        #expect(AntigravitySource.defaultRoots(home: home.root).contains { $0.standardizedFileURL == t3ACP.standardizedFileURL })
    }

    @Test func cursorSymlinkedChatIsCountedTwice() async throws {
        let home = try TempProjects()
        let chats = home.root.appendingPathComponent("chats")
        let folder = chats.appendingPathComponent("hash/agent")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(folder.appendingPathComponent("store.db").path, &db) == SQLITE_OK)
        func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        run("CREATE TABLE meta (key TEXT, value TEXT)")
        run("CREATE TABLE blobs (id TEXT, data BLOB)")
        let meta = json(["createdAt": 1792317600000, "latestRootBlobId": "root"])
        run("INSERT INTO meta VALUES ('0', '\(Data(meta.utf8).hexString)')")
        run("INSERT INTO blobs VALUES ('root', X'0a01aa')")
        run(#"INSERT INTO blobs VALUES ('aa', X'\#(Data(#"{"role":"assistant","content":"x"}"#.utf8).hexString)')"#)
        sqlite3_close(db)

        try FileManager.default.createSymbolicLink(at: chats.appendingPathComponent("alias"), withDestinationURL: chats.appendingPathComponent("hash"))
        let source = CursorSource(chatsURL: chats, ideStateURL: home.root.appendingPathComponent("missing.vscdb"))
        let data = await source.refresh()
        #expect(data.sessionStarts.count == 1)
        #expect(data.messageBuckets.values.reduce(0, +) == 1)
    }

    @Test func cursorReadsACPSessions() async throws {
        let home = try TempProjects()
        let acp = home.root.appendingPathComponent("acp-sessions")
        let folder = acp.appendingPathComponent("hash/agent")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(folder.appendingPathComponent("store.db").path, &db) == SQLITE_OK)
        func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        run("CREATE TABLE meta (key TEXT, value TEXT)")
        run("CREATE TABLE blobs (id TEXT, data BLOB)")
        let meta = json(["createdAt": 1792317600000, "latestRootBlobId": "root"])
        run("INSERT INTO meta VALUES ('0', '\(Data(meta.utf8).hexString)')")
        run("INSERT INTO blobs VALUES ('root', X'0a01aa')")
        run(#"INSERT INTO blobs VALUES ('aa', X'\#(Data(#"{"role":"user","content":"hi"}"#.utf8).hexString)')"#)
        sqlite3_close(db)

        try FileManager.default.createSymbolicLink(at: acp.appendingPathComponent("alias"), withDestinationURL: acp.appendingPathComponent("hash"))
        let source = CursorSource(chatsURL: home.root.appendingPathComponent("chats"), ideStateURL: home.root.appendingPathComponent("missing.vscdb"))
        #expect(source.watchedPaths.contains(acp.path))
        let data = await source.refresh()
        #expect(data.sessionStarts.count == 1)
        #expect(data.messageBuckets.values.reduce(0, +) == 1)
    }
}

extension ProviderTests {
    @Test func modelsAreGroupedByDisplayName() {
        var data = UsageData()
        let bucket = FileRecord.bucket(now.timeIntervalSince1970 - 3600)
        data.usage = [
            UsageRecord(bucket: bucket, model: "claude-opus-5-5", tokens: TokenCounts(input: 10, output: 10)),
            UsageRecord(bucket: bucket, model: "claude-opus-5-5-xhigh", tokens: TokenCounts(input: 20, output: 20)),
            UsageRecord(bucket: bucket, model: "gpt-6-1-sol-high", tokens: TokenCounts(input: 5)),
        ]
        let grouped = StatsBuilder.build(data, range: .all, now: now, clock: utc)
        #expect(grouped.models.map(\.name) == ["Opus 5.5", "GPT-6.1 Sol"])
        #expect(grouped.models.first?.tokens.total == 60)
        // Raw IDs for checking against other tools.
        let raw = StatsBuilder.build(data, range: .all, now: now, clock: utc, groupingModels: false)
        #expect(raw.models.count == 3)
        #expect(raw.favoriteModel?.id == "claude-opus-5-5-xhigh")
    }
}

import SQLite3

extension ProviderTests {
    @Test func devinCountsCopiedMessagesOnce() async throws {
        let home = try TempProjects()
        let folder = home.root.appendingPathComponent("cli")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(folder.appendingPathComponent("sessions.db").path, &db) == SQLITE_OK)
        func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        let start = Int(Timestamp.parse("2026-10-18T10:00:00Z")!)
        run("CREATE TABLE sessions (id TEXT PRIMARY KEY, model TEXT, created_at INTEGER, hidden INTEGER)")
        run("CREATE TABLE message_nodes (row_id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, created_at INTEGER, chat_message TEXT)")
        run("INSERT INTO sessions VALUES ('s1', 'claude-opus-5-5-xhigh', \(start), 0), ('bg', 'swe-2', \(start), 1)")
        func message(_ id: String, _ role: String, prompt: Bool = false, tokens: (Int, Int, Int)? = nil, model: String? = nil) -> String {
            var metadata: [String: Any] = ["created_at": "2026-10-18T10:00:05Z", "is_user_input": prompt]
            if let model { metadata["generation_model"] = model }
            if let (input, output, cacheRead) = tokens {
                metadata["metrics"] = ["input_tokens": input, "output_tokens": output, "cache_read_tokens": cacheRead]
            }
            // As Devin writes it: message_id first, then role, which the reader looks for near the start.
            return #"{"message_id":"\#(id)","role":"\#(role)","content":"x","metadata":\#(json(metadata))}"#
        }
        let rows = [
            ("s1", message("u1", "user", prompt: true)),
            ("s1", message("ctx", "user")),
            ("s1", message("a1", "assistant", tokens: (100, 10, 1000), model: "claude-opus-5-5-xhigh")),
            // History rewritten into new nodes: the same messages again.
            ("s1", message("u1", "user", prompt: true)),
            ("s1", message("a1", "assistant", tokens: (100, 10, 1000), model: "claude-opus-5-5-xhigh")),
            ("s1", message("t1", "tool")),
            ("bg", message("b1", "assistant", tokens: (5, 5, 0))),
        ]
        for (session, json) in rows {
            run("INSERT INTO message_nodes (session_id, created_at, chat_message) VALUES ('\(session)', \(start), '\(json)')")
        }
        sqlite3_close(db)

        let data = await DevinSource(root: home.root).refresh()
        let stats = StatsBuilder.build(data, range: .all, now: now, clock: utc)
        #expect(stats.sessions == 1)
        // The typed prompt and the reply; not the injected context, the copies or the hidden session.
        #expect(stats.messages == 2)
        #expect(stats.totalTokens == 1110 + 10)
        #expect(stats.models.map(\.name) == ["Opus 5.5", "SWE 2"])
    }

    @Test func devinReplacementDatabaseRetainsOldRowCursor() throws {
        let home = try TempProjects()
        let path = home.root.appendingPathComponent("sessions.db").path
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        run("CREATE TABLE sessions (id TEXT, created_at INTEGER, hidden INTEGER, model TEXT)")
        run("CREATE TABLE message_nodes (row_id INTEGER PRIMARY KEY, session_id TEXT, created_at INTEGER, chat_message TEXT)")
        run("INSERT INTO sessions VALUES ('s', 1792317600, 0, 'gpt-5')")
        run(#"INSERT INTO message_nodes VALUES (100, 's', 1792317601, '{"message_id":"old","role":"assistant","metadata":{"metrics":{"input_tokens":100}}}')"#)
        var database = DevinSource.Database()
        #expect(database.read(try #require(SQLiteReader(path: path))))
        run("DELETE FROM message_nodes")
        run(#"INSERT INTO message_nodes VALUES (1, 's', 1792317602, '{"message_id":"new","role":"assistant","metadata":{"metrics":{"input_tokens":200}}}')"#)
        #expect(database.read(try #require(SQLiteReader(path: path))))
        #expect(database.lastRow == 1)
        #expect(Array(database.messages.keys) == ["new"])
        #expect(database.messages["new"]?.tokens.input == 200)
    }

    @Test func devinRewrittenMessageKeepsPartialUsage() throws {
        let home = try TempProjects()
        let path = home.root.appendingPathComponent("sessions.db").path
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        run("CREATE TABLE sessions (id TEXT, created_at INTEGER, hidden INTEGER, model TEXT)")
        run("CREATE TABLE message_nodes (row_id INTEGER PRIMARY KEY, session_id TEXT, created_at INTEGER, chat_message TEXT)")
        run("INSERT INTO sessions VALUES ('s', 1792317600, 0, 'gpt-5')")
        for (i, output) in [0, 50].enumerated() {
            let json = #"{"message_id":"a","role":"assistant","metadata":{"metrics":{"input_tokens":100,"output_tokens":\#(output)}}}"#
            run("INSERT INTO message_nodes VALUES (\(i + 1), 's', 1792317601, '\(json)')")
        }
        var database = DevinSource.Database()
        #expect(database.read(try #require(SQLiteReader(path: path))))
        #expect(database.messages.count == 1)
        #expect(database.messages["a"]?.tokens == TokenCounts(input: 100, output: 50))
    }

    @Test func devinCountsRequestCopiesOnce() async throws {
        let home = try TempProjects()
        let folder = home.root.appendingPathComponent("cli")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(folder.appendingPathComponent("sessions.db").path, &db) == SQLITE_OK)
        func run(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
        let start = Int(Timestamp.parse("2026-10-18T10:00:00Z")!)
        run("CREATE TABLE sessions (id TEXT PRIMARY KEY, model TEXT, created_at INTEGER, hidden INTEGER)")
        run("CREATE TABLE message_nodes (row_id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, created_at INTEGER, chat_message TEXT)")
        run("INSERT INTO sessions VALUES ('s1', 'gpt-5', \(start), 0)")
        for output in [10, 40] {
            let node = #"{"role":"assistant","metadata":{"request_id":"req_1","generation_model":"gpt-5","created_at":"2026-10-18T10:00:05Z","metrics":{"input_tokens":100,"output_tokens":\#(output)}}}"#
            run("INSERT INTO message_nodes (session_id, created_at, chat_message) VALUES ('s1', \(start), '\(node)')")
        }
        let plain = #"{"role":"assistant","metadata":{"request_id":"","generation_model":"gpt-5","created_at":"2026-10-18T10:00:06Z","metrics":{"input_tokens":50,"output_tokens":5}}}"#
        run("INSERT INTO message_nodes (session_id, created_at, chat_message) VALUES ('s1', \(start), '\(plain)')")
        sqlite3_close(db)

        let data = await DevinSource(root: home.root).refresh()
        let stats = StatsBuilder.build(data, range: .all, now: now, clock: utc)
        #expect(data.usage.count == 2)
        #expect(stats.totalTokens == 140 + 55)
        #expect(stats.messages == 3)
    }
}

extension ProviderTests {
    @Test func cursorIndexKeepsEveryField() {
        var chat = CursorSource.Chat(id: "hash/agent")
        chat.stamp = DatabaseStamp(size: 10, modified: 1.5, walSize: 3, walModified: 2.5)
        chat.sessions = [100, 200]
        chat.messages = [1: 5, 2: 6]
        chat.usage = [
            1: UsageRecord(bucket: 5, model: "claude-opus-5-5", tokens: TokenCounts(input: 1, output: 2, cacheRead: 3, cacheWrite: 4),
                           cacheWriteHour: 2, speed: .fast, cost: 0.25),
            2: UsageRecord(bucket: 6, model: "cursor", tokens: TokenCounts(input: 7)),
        ]
        let saved = CursorIndex.decode(Data(CursorIndex.encode(["/chat": chat, "/ide": CursorSource.Chat(id: "ide")])))
        #expect(saved?.count == 2)
        #expect(saved?["/chat"]?.id == chat.id)
        #expect(saved?["/chat"]?.stamp == chat.stamp)
        #expect(saved?["/chat"]?.sessions == chat.sessions)
        #expect(saved?["/chat"]?.messages == chat.messages)
        #expect(saved?["/chat"]?.usage == chat.usage)
        #expect(saved?["/ide"]?.stamp == nil)
        #expect(CursorIndex.decode(Data(CursorIndex.encode(["/chat": chat]).dropLast())) == nil)
    }

    @Test func cursorRelaunchReadsTheIDEDatabaseCursorWroteToWhileClosed() async throws {
        let home = try TempProjects()
        let state = home.root.appendingPathComponent("state.vscdb")
        let cache = home.root.appendingPathComponent("cache/cursor-local.json")
        let created = 1792317600000
        func run(_ sql: String) {
            var db: OpaquePointer?
            #expect(sqlite3_open(state.path, &db) == SQLITE_OK)
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
            sqlite3_close(db)
        }
        func bubble(_ id: String) {
            run(#"INSERT INTO cursorDiskKV VALUES ('bubbleId:c1:\#(id)', '{"type":1,"createdAt":\#(created),"tokenCount":{"inputTokens":10,"outputTokens":5}}')"#)
        }
        func launch(readOnly: Bool = false) -> CursorSource {
            CursorSource(chatsURL: home.root.appendingPathComponent("chats"), ideStateURL: state, cacheURL: cache, readOnly: readOnly)
        }
        run("CREATE TABLE cursorDiskKV (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB)")
        run(#"INSERT INTO cursorDiskKV VALUES ('composerData:c1', '{"createdAt":\#(created),"fullConversationHeadersOnly":[{}]}')"#)
        bubble("b1")

        // Saved once read, without waiting for the app to quit.
        #expect(await launch().refresh().messageBuckets.values.reduce(0, +) == 1)
        #expect(FileManager.default.fileExists(atPath: CursorSource.binaryURL(cache).path))

        // Cursor runs while the app is closed; its modification time is what tells the next launch.
        try await Task.sleep(for: .milliseconds(10))
        bubble("b2")
        #expect(await launch().refresh().messageBuckets.values.reduce(0, +) == 2)

        // A read-only run takes what's saved and never writes it.
        try FileManager.default.removeItem(at: CursorSource.binaryURL(cache))
        #expect(await launch(readOnly: true).refresh().messageBuckets.values.reduce(0, +) == 2)
        #expect(!FileManager.default.fileExists(atPath: CursorSource.binaryURL(cache).path))
    }
}
