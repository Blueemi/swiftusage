import Foundation
import Synchronization
import Testing
@testable import UsageCore

struct AmpTests {
    let now = Date(timeIntervalSince1970: Timestamp.parse("2026-10-18T20:00:00Z")!)

    // MARK: Limits

    @Test func readsRemainingPoolsSeparatelyFromCreditsAndLinkedSubscriptions() {
        let card = AmpLimits.limits("""
        Signed in as example@example.org (example)
        **Amp Free:** 0% remaining today (resets daily) - https://ampcode.com/settings
        **Amp Megawatt Tier:** agent usage $32.50 of $50.00 remaining (65%), orb usage 1,600.0h of 2,000h a1.small orb hours remaining (80%) - period 2026-10-01 to 2026-11-01, resets upon renewal in 13 days
        **Individual credits:** $4.50 remaining (set up auto-reload to avoid running out) - https://ampcode.com/settings
        **Claude Subscription:** weekly limit 10% remaining
        **All-time orbs started:** 3

        ## How Usage Is Charged
        - Self-hosted orbs: free.
        """, now: now)
        #expect(card.plan == "Megawatt")
        #expect(card.account == "example@example.org")
        #expect(card.meters.map(\.id) == ["amp-free", "agent", "orb"])
        #expect(card.meters.map(\.used) == [100, 17.5, 400])
        #expect(card.meters.map(\.limit) == [100, 50, 2000])
        #expect(card.meters.map(\.unit) == [.percent, .dollars, .count])
        let end = Date(timeIntervalSince1970: Timestamp.parse("2026-11-01T00:00:00Z")!)
        #expect(card.meters.map(\.resetsAt) == [nil, end, end])
        #expect(card.meters[1].period == TimeInterval(31 * 86_400))
        #expect(card.notes.map(\.value) == ["$4.50"])

        // Past the last day's midnight, the same period's usage still stands.
        let late = AmpLimits.limits("Amp Gigawatt Tier: agent usage $5 of $20 remaining - period 2026-09-18 to 2026-10-18, ends in 0 days", now: now)
        #expect(late.meters.map(\.used) == [15])
        #expect(late.meters.first?.resetsAt == nil)
    }

    @Test func readsWorkspaceAndEnterpriseAccounts() {
        let workspace = AmpLimits.limits("""
        Signed in as user@example.com (org)
        **Workspace acme:** -$0.02 remaining - https://ampcode.com/workspaces/acme
        **ChatGPT Subscription (Legacy) "user@example.com's subscription":** usage unavailable right now - https://ampcode.com/settings/model-routing
        **All-time orbs started:** 100
        """)
        #expect(workspace.problem == nil)
        #expect(workspace.notes.map(\.label) == ["acme credits"])
        #expect(workspace.notes.map(\.value) == ["-$0.02"])

        let enterprise = AmpLimits.limits("""
        Signed in as member@example.test (member)
        **Workspace example:** usage paid by your enterprise - https://ampcode.com/workspaces/example
        """)
        #expect(enterprise.problem == nil)
        #expect(enterprise.plan == "Enterprise")
        #expect(enterprise.notes.map(\.value) == ["Paid by enterprise"])
    }

    @Test func readsOlderWordings() {
        let plain = AmpLimits.limits("Signed in as a@b.c\nIndividual credits: $0.00 remaining - https://ampcode.com/settings")
        #expect(plain.notes.map(\.value) == ["$0"])
        let older = AmpLimits.limits("""
        Signed in as a@b.c (a)
        Amp Free: $4.50/$10 remaining (replenishes +$0.42/hour) - https://ampcode.com/settings#amp-free
        Subscription Gigawatt: 73% other usage and 91% orb usage remaining - resets upon renewal in 5 days
        """, now: now)
        #expect(older.plan == "Gigawatt")
        #expect(older.meters.map(\.used) == [5.5, 27, 9])
        let ahead = older.meters[1].resetsAt?.timeIntervalSince(now) ?? 0
        #expect(abs(ahead - 5 * 86_400) <= 43_200)
        #expect(AmpLimits.limits("**Amp Megawatt Subscription:** 68% other usage and 97% orb usage remaining").plan == "Megawatt")
        #expect(AmpLimits.limits("unrecognized").problemKind == .unexpectedResponse)
    }

    @Test func failuresSayWhatWentWrongAndKeepTheLastValues() async {
        func read(_ errors: String?) async -> [AccountLimits] {
            let cli = AmpCLI { _, _ in errors.map { Command.Output(status: 1, text: "", errors: $0) } }
            return await AmpLimits.fetch(cli, login: .init(key: "legacy"))
        }
        #expect(await read("Error: Invalid or missing API key. Run 'amp login' to authenticate.").first?.problemKind == .loginExpired)
        #expect(await read("Error: Cannot reach Amp servers. Are you offline?").first?.problemKind == .unreachable)
        #expect(await read(nil).first?.problemKind == .unreachable)
        #expect(await read("Error: something broke").first?.problemKind == .serviceUnavailable)
        #expect(await read(#"Error: Unknown command "usage"."#).isEmpty)

        let card = AmpLimits.limits("Signed in as a@b.c\nAmp Free: 50% remaining today (resets daily)")
        var missing: [String: Date] = [:]
        let failed = LimitsSources.update([card], with: await read(nil), asked: [.amp], missingSince: &missing)
        #expect(failed.map(\.id) == [card.id])
        #expect(failed.first?.problem != nil)
        #expect(failed.first?.meters == card.meters)
    }

    @Test func onlyASavedLoginCounts() throws {
        let home = try TempProjects()
        func login(_ environment: [String: String] = [:]) -> AmpCLI.Login? { AmpCLI.login(in: home.root, environment: environment) }
        #expect(login() == nil)
        #expect(login(["AMP_API_KEY": "k"]) != nil)
        try home.write("secrets.json", [#"{"apiKey@https://ampcode.com/":"k"}"#])
        #expect(login() == AmpCLI.Login(key: "legacy:https://ampcode.com/"))
        try home.write("accounts.json", [#"""
        {"version":1,"accounts":[{"serverURL":"https://ampcode.com/","userID":"u1","email":"one@x.com"},
         {"serverURL":"https://ampcode.com/","userID":"u2","email":"two@x.com"}],"active":{"https://ampcode.com/":"u2"},
         "legacyHandled":{"https://ampcode.com/":true},"legacyDisabled":false}
        """#])
        #expect(login() == AmpCLI.Login(email: "two@x.com", key: "u2"))
        // Signing out leaves the older key behind.
        try home.write("accounts.json", [#"{"version":1,"accounts":[],"active":{},"legacyHandled":{"https://ampcode.com/":true},"legacyDisabled":false}"#])
        #expect(login() == nil)
    }

    @Test func theNewestCLIIsUsedAndTheEditorIsNot() throws {
        let home = try TempProjects()
        func tool(_ path: String, age: Double) throws {
            let url = try home.write(path, ["#!/bin/sh"])
            try FileManager.default.setAttributes([.posixPermissions: 0o755, .modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        try tool("old/amp", age: 100)
        try tool("new/amp", age: 50)
        try tool("Cellar/amp/0.7/bin/amp", age: 0)
        try FileManager.default.createDirectory(at: home.root.appendingPathComponent("brew"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home.root.path + "/brew/amp", withDestinationPath: home.root.path + "/Cellar/amp/0.7/bin/amp")
        let folders = ["old", "brew", "new", "none"].map { home.root.path + "/" + $0 }
        #expect(AmpCLI.choose(in: folders) == home.root.path + "/new/amp")
        #expect(AmpCLI.choose(in: [home.root.path + "/brew"]) == nil)
    }

    @Test func commandsCanKeepTheirErrors() async {
        let output = await Command.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "echo out; echo bad >&2; exit 1"], timeout: 10, keepingErrors: true)
        #expect(output == Command.Output(status: 1, text: "out\n", errors: "bad\n"))
    }

    // MARK: Threads

    static let thread = #"""
    {"id":"T-one","created":1792353600000,"messages":[
      {"role":"user","messageId":1,"content":[{"type":"text","text":"hi"}]},
      {"role":"assistant","messageId":2,"usage":{"timestamp":"2026-10-18T21:00:00Z","model":"test","inputTokens":7,"outputTokens":3,"totalInputTokens":37,"cacheReadInputTokens":20,"cacheCreationInputTokens":10}},
      {"role":"user","messageId":3,"content":[{"type":"tool_result"}],"subagentRuns":[{"toolUseID":"t","responses":[{"messageID":"M-1","usage":{"model":"child","outputTokens":5}}]}]}
    ]}
    """#

    @Test func replacesWholeThreadsAndSkipsToolResults() async throws {
        let home = try TempProjects()
        let source = AmpSource(root: home.root)
        try home.write("T-one.json", [Self.thread])
        let first = await source.refresh()
        #expect(first.sessionStarts == [1792353600])
        #expect(first.messageBuckets.values.reduce(0, +) == 2)
        #expect(first.usage.map(\.tokens.total).sorted() == [5, 40])
        #expect(first.usage.first { $0.model == "test" }?.tokens == TokenCounts(input: 7, output: 3, cacheRead: 20, cacheWrite: 10))
        try home.write("T-one.json", ["{"])
        #expect(await source.refresh().sameHistory(as: first))
        try home.write("T-one.json", [Self.thread.replacingOccurrences(of: "test", with: "another")])
        let updated = await source.refresh()
        #expect(updated.usage.map(\.model).sorted() == ["another", "child"])
        // A second copy, and a thread nobody wrote in.
        try home.write("T-copy.json", [Self.thread.replacingOccurrences(of: "test", with: "another")])
        try home.write("T-empty.json", [#"{"id":"T-empty","created":1792353600000,"messages":[]}"#])
        #expect(await source.refresh().sameHistory(as: updated))
        try FileManager.default.moveItem(at: home.root.appendingPathComponent("T-one.json"), to: home.root.appendingPathComponent("T-two.json"))
        #expect(await source.refresh().sameHistory(as: updated))
    }

    @Test func onlyPromptsAPersonWroteAreMessages() throws {
        let thread = try #require(AmpThread(Data(#"""
        {"id":"T-a","created":1792353600000,"agentMode":"deep","messages":[
          {"role":"user","content":[{"type":"text","text":"cut \ud83d here \\"}]},
          {"role":"user","meta":{"fromAutomation":true},"content":[{"type":"text","text":"tick"}]},
          {"role":"user","meta":{"fromExecutorThreadID":"T-b"},"content":[{"type":"text","text":"do it"}]},
          {"role":"user","content":[{"type":"text","text":"context","hidden":true}]},
          {"role":"user","content":[{"type":"text","text":"This message comes from Amp, not from the user. Done."}]},
          {"role":"assistant","usage":{"inputTokens":10,"outputTokens":2,"cacheReadInputTokens":null,"features":["fast"]}},
          {"role":"assistant","usage":{"model":"gpt-6-astra","inputTokens":10,"outputTokens":2,"features":["plaid"]}}
        ]}
        """#.utf8), fallbackID: "x"))
        #expect(thread.record.messages.count == 3)
        let speeds = Dictionary(uniqueKeysWithValues: thread.record.usage.values.map { ($0.model, $0.speed) })
        #expect(speeds == ["amp-deep": .fast, "gpt-6-astra": .ultrafast])

        let imported = AmpThread(Data(#"{"id":"T-i","created":1792353600000,"meta":{"imported":{"sourceThreadID":"s"}},"messages":[{"role":"user","content":"hi"}]}"#.utf8), fallbackID: "x")
        #expect(imported?.record.sessionStart == nil)
    }

    @Test func olderThreadsTakeTimesAndExtraCallsFromTheirLedger() throws {
        let thread = try #require(AmpThread(Data(#"""
        {"id":"T-old","created":1792353600000,"messages":[
          {"role":"user","messageId":0,"meta":{"sentAt":1792360800000},"content":[{"type":"text","text":"hi"}]},
          {"role":"assistant","messageId":1,"usage":{"inputTokens":9,"outputTokens":30,"cacheReadInputTokens":100}},
          {"role":"user","messageId":2,"content":[{"type":"tool_result","toolUseID":"f","run":{"~debug":{"inferences":[{"usage":{"model":"finder","inputTokens":4,"outputTokens":1,"cacheReadInputTokens":50}}]}}}]}
        ],"usageLedger":{"events":[
          {"id":"1","timestamp":"2026-10-18T22:00:00Z","model":"haiku","tokens":{"input":20,"output":2},"operationType":"title-generation","toMessageId":0},
          {"id":"2","timestamp":"2026-10-19T00:00:00Z","model":"opus","tokens":{"input":9,"output":30},"operationType":"inference","toMessageId":1},
          {"id":"3","timestamp":"2026-10-19T00:00:00Z","model":"finder","tokens":{"input":4,"output":1},"operationType":"codebase-search","toMessageId":1,"toolUseID":"f"}
        ]}}
        """#.utf8), fallbackID: "x"))
        let usage = Dictionary(uniqueKeysWithValues: thread.record.usage.values.map { ($0.model, $0) })
        #expect(usage.mapValues(\.tokens.total) == ["haiku": 22, "opus": 139, "finder": 55])
        let midnight = FileRecord.bucket(Timestamp.parse("2026-10-19T00:00:00Z")!)
        #expect(usage["opus"]?.bucket == midnight)
        #expect(usage["finder"]?.bucket == midnight)
        #expect(Set(thread.record.messages.values) == [FileRecord.bucket(1792360800), midnight])
    }

    // MARK: Fetching

    /// An account's threads as the CLI serves them.
    final class Server: Sendable {
        struct Thread { var listed: String; var active: String; var body: String? }
        let threads = Mutex<[String: Thread]>([:])
        let exported = Mutex<[String]>([])
        let offline = Mutex(false)

        var cli: AmpCLI {
            AmpCLI { [self] arguments, _ in
                if offline.withLock({ $0 }) { return Command.Output(status: 1, text: "", errors: "Error: Cannot reach Amp servers. Are you offline?") }
                let all = threads.withLock { $0 }
                func json(_ rows: [[String: Any]]) -> Command.Output {
                    Command.Output(status: 0, text: String(decoding: try! JSONSerialization.data(withJSONObject: rows), as: UTF8.self))
                }
                switch arguments[1] {
                case "list": return json(all.map { ["id": $0.key, "updated": $0.value.listed, "messageCount": 1] })
                case "search": return json(all.map { ["id": $0.key, "updatedAt": $0.value.active] })
                default:
                    exported.withLock { $0.append(arguments[2]) }
                    guard let body = all[arguments[2]]?.body else { return Command.Output(status: 1, text: "", errors: "Error: broke") }
                    return Command.Output(status: 0, text: body)
                }
            }
        }

        func take() -> [String] {
            exported.withLock { ids in
                defer { ids = [] }
                return ids.sorted()
            }
        }
    }

    @Test func fetchesOnlyWhatChanged() async {
        let server = Server()
        let login = AmpCLI.Login(key: "u")
        let start = Timestamp.parse("2026-10-20T00:00:00Z")!
        let one = Self.thread, two = Self.thread.replacingOccurrences(of: "T-one", with: "T-two")
        server.threads.withLock {
            $0 = ["T-one": .init(listed: "2026-10-18T20:00:00Z", active: "2026-10-18T21:00:00Z", body: one),
                  "T-two": .init(listed: "2026-10-18T20:00:00Z", active: "2026-10-18T21:00:00Z", body: two),
                  "--help": .init(listed: "", active: "", body: one)]
        }
        var records = await AmpSync.update([:], cli: server.cli, login: login, now: start).records
        #expect(server.take() == ["T-one", "T-two"])
        #expect(records["T-one"]?.usage.count == 2)

        records = await AmpSync.update(records, cli: server.cli, login: login, now: start + 300).records
        #expect(server.take().isEmpty)

        // The agent worked on without a new prompt.
        server.threads.withLock { $0["T-two"]?.active = "2026-10-20T00:06:00Z" }
        records = await AmpSync.update(records, cli: server.cli, login: login, now: start + 600).records
        #expect(server.take() == ["T-two"])
        // Fetched while in use, it's looked at once more later.
        records = await AmpSync.update(records, cli: server.cli, login: login, now: start + 3600).records
        #expect(server.take() == ["T-two"])
        records = await AmpSync.update(records, cli: server.cli, login: login, now: start + 7200).records
        #expect(server.take().isEmpty)

        // A thread that won't export is tried three times and keeps what it had.
        server.threads.withLock { $0["T-one"] = .init(listed: "2026-10-20T02:00:00Z", active: "2026-10-20T02:00:00Z", body: nil) }
        for step in 1...5 {
            records = await AmpSync.update(records, cli: server.cli, login: login, now: start + 7200 + Double(step) * 300).records
        }
        #expect(server.take() == ["T-one", "T-one", "T-one"])
        #expect(records["T-one"]?.usage.count == 2)

        server.offline.withLock { $0 = true }
        #expect(await AmpSync.update(records, cli: server.cli, login: login, now: start + 20_000).records == records)
    }

    @Test func fetchedThreadsAreKeptAndNotCountedTwice() async throws {
        let home = try TempProjects()
        try home.write("threads/T-one.json", [Self.thread])
        let server = Server()
        server.threads.withLock { $0 = ["T-one": .init(listed: "2026-10-18T20:00:00Z", active: "2026-10-18T21:00:00Z", body: Self.thread)] }
        let cache = home.root.appendingPathComponent("cache/amp.bin")
        let root = home.root.appendingPathComponent("threads")
        let cli = server.cli
        let live = AmpSource(root: root, server: AmpSync(cacheURL: cache, readOnly: false, waits: true) { (cli, .init(key: "u")) })
        #expect(await live.refresh().sessionStarts.count == 1)

        // Signed out since, and the local copy gone.
        let later = AmpSource(root: home.root.appendingPathComponent("none"), server: AmpSync(cacheURL: cache, readOnly: true, waits: true) { nil })
        let data = await later.refresh()
        #expect(data.sessionStarts.count == 1)
        #expect(data.usage.count == 2)
    }
}
