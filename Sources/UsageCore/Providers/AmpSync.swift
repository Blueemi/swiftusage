import Foundation

/// Fetches the threads Amp keeps on its servers through its CLI: `amp threads list` names them and
/// `amp threads export` gives each one whole. Only each thread's summary is kept, in the cache folder, so
/// after the first fetch only threads that changed are fetched again. A thread deleted on Amp, or an
/// account signed out of, keeps its history.
public struct AmpSync: Sendable {
    /// Where the summaries are kept, or nil to keep them in memory only.
    let cacheURL: URL?
    let readOnly: Bool
    /// Whether a read waits for the fetch, as the terminal commands do. The app counts what it has and reads
    /// Amp again as a fetch brings more.
    let waits: Bool
    let connect: @Sendable () -> (cli: AmpCLI, login: AmpCLI.Login)?

    /// Each export starts the CLI and takes a second or two.
    static let concurrency = 3
    static let interval: TimeInterval = 240
    /// How long a terminal command spends fetching threads. What the app has fetched is there at once.
    static let waitingBudget: TimeInterval = 60
    static let pageSize = 200
    static let maxPages = 100
    /// The most `amp threads search` returns.
    static let searchLimit = 100
    /// Failed exports of one revision of a thread before it's left until it changes.
    static let attempts = 3
    static let cacheVersion = 1
    /// The record that holds how far fetching got, beside the threads'.
    static let stateKey = "state"

    public static func live(cached: Bool = true, readOnly: Bool = false, waits: Bool = false) -> AmpSync {
        AmpSync(cacheURL: cached ? Remembered<Data>.inCaches("amp-threads.bin") : nil, readOnly: readOnly, waits: waits,
                connect: { AmpCLI.signedIn() })
    }

    func load() -> [String: FileRecord] {
        guard let cacheURL, let data = try? Data(contentsOf: cacheURL), let saved = IndexFile.decode(data),
              saved.header.version == Self.cacheVersion else { return [:] }
        return saved.records
    }

    func save(_ records: [String: FileRecord]) {
        guard let cacheURL, !readOnly else { return }
        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(IndexFile.encode(version: Self.cacheVersion, root: "amp", records: records)).write(to: cacheURL, options: .atomic)
    }

    /// What fetching knows of one thread, kept in its record's `context`.
    struct Mark: Equatable {
        /// Its row in `amp threads list` when it was fetched.
        var listed = ""
        /// When it last changed, as `amp threads search` or the export said.
        var active: Double = 0
        /// When to fetch it again though nothing says it changed: it was fetched while in use.
        var recheck: Double?
        var failures = 0
        var length = 0

        init() {}

        init(_ record: FileRecord) {
            let context = record.context ?? [:]
            listed = context["l"] ?? ""
            active = context["a"].flatMap(Double.init) ?? 0
            recheck = context["r"].flatMap(Double.init)
            failures = context["f"].flatMap(Int.init) ?? 0
            length = Int(clamping: record.size)
        }

        func write(to record: inout FileRecord) {
            var context = ["l": listed, "a": String(active)]
            if let recheck { context["r"] = String(recheck) }
            if failures > 0 { context["f"] = String(failures) }
            record.context = context
            record.size = UInt64(max(0, length))
        }
    }

    struct Wanted: Equatable {
        var id: String
        var listed: String?
        var active: Double?
        var order: Double = 0
    }

    struct Outcome {
        var records: [String: FileRecord]
        /// Threads left for another time.
        var remaining = 0
    }

    /// `known` brought up to date. `progress` hears what's in so far every few seconds of a long fetch.
    static func update(_ known: [String: FileRecord], cli: AmpCLI, login: AmpCLI.Login, now: Double,
                       budget: TimeInterval? = nil,
                       progress: (@Sendable ([String: FileRecord]) async -> Void)? = nil) async -> Outcome {
        let began = Date()
        var records = known
        var state = known[stateKey]?.context ?? [:]
        let scope = "done:" + login.key
        let last = state["last:" + login.key].flatMap(Double.init)
        let full = state[scope].flatMap(Double.init).map { now - $0 > .day } ?? true

        var wanted: [String: Wanted] = [:]
        func want(_ id: String, listed: String? = nil, active: Double? = nil, order: Double) {
            var entry = wanted[id] ?? Wanted(id: id)
            entry.listed = listed ?? entry.listed
            entry.active = active ?? entry.active
            entry.order = max(entry.order, order)
            wanted[id] = entry
        }

        // The list is in order of each thread's last prompt, so a page with nothing new ends the look.
        var complete = false
        var offset = 0
        for _ in 0..<maxPages {
            let output = await cli.run(["threads", "list", "--json", "--include-archived", "--limit", String(pageSize),
                                        "--offset", String(offset)], 30)
            guard AmpCLI.failure(output) == nil, let rows = rows(output) else {
                if offset == 0 { return Outcome(records: known) }
                break
            }
            var news = false
            for row in rows {
                guard let id = threadID(row["id"]) else { continue }
                let stamp = (row["updated"] as? String ?? "") + "/" + String(Int(saturating: JSONValue.number(row["messageCount"]) ?? 0))
                if isDue(known[id], listed: stamp, active: nil, now: now) {
                    news = true
                    want(id, listed: stamp, order: JSONValue.date(row["updated"])?.timeIntervalSince1970 ?? 0)
                }
            }
            offset += rows.count
            if rows.count < pageSize { complete = true; break }
            if !full, !news { complete = true; break }
        }

        // The list doesn't move while an agent works on, or when a schedule wakes it. Search does.
        for (id, active) in await recentlyActive(cli, since: last) {
            let listed = wanted[id]?.listed
            if isDue(known[id], listed: listed, active: active, now: now) { want(id, active: active, order: active) }
        }
        for (id, record) in known where id != stateKey && wanted[id] == nil {
            let mark = Mark(record)
            if let recheck = mark.recheck, recheck <= now { want(id, order: mark.active) }
        }

        var queue = wanted.values.sorted { ($0.order, $0.id) > ($1.order, $1.id) }[...]
        var remaining = 0
        var failedInARow = 0
        var reported = Date()
        await withTaskGroup(of: (Wanted, Fetched).self) { group in
            func next() {
                guard failedInARow < 6, !Task.isCancelled, budget.map({ Date().timeIntervalSince(began) < $0 }) ?? true,
                      let entry = queue.popFirst() else { return }
                group.addTask { (entry, await fetch(entry.id, cli: cli)) }
            }
            for _ in 0..<concurrency { next() }
            for await (entry, fetched) in group {
                let before = records[entry.id]
                var mark = before.map(Mark.init) ?? Mark()
                var record = before ?? FileRecord(isSubagent: false)
                let same = (entry.listed ?? mark.listed) == mark.listed && (entry.active ?? 0) <= mark.active + 1
                switch fetched {
                case .thread(let thread):
                    failedInARow = 0
                    // An export caught mid-write can come back short.
                    if thread.length > 0 || mark.length == 0 {
                        record = thread.record
                        mark.length = thread.length
                    }
                    let latest = thread.record.usage.values.map(\.bucket).max().map { Double($0) * FileRecord.quarterHour } ?? 0
                    mark.active = max(mark.active, entry.active ?? 0, thread.updated ?? 0)
                    mark.listed = entry.listed ?? mark.listed
                    mark.failures = 0
                    mark.recheck = recheck(after: now, active: max(mark.active, latest), busy: thread.isBusy)
                case .stop:
                    failedInARow = .max
                    remaining += 1
                    continue
                case .gone, .failed:
                    if case .failed = fetched { failedInARow += 1 }
                    mark.failures = same ? mark.failures + 1 : 1
                    if case .gone = fetched { mark.failures = attempts }
                    mark.listed = entry.listed ?? mark.listed
                    mark.active = max(mark.active, entry.active ?? 0)
                    mark.recheck = mark.failures < attempts ? now + interval : nil
                }
                mark.write(to: &record)
                records[entry.id] = record
                if let progress, Date().timeIntervalSince(reported) > 5 {
                    reported = Date()
                    await progress(records)
                }
                next()
            }
        }
        remaining += queue.count
        if complete, remaining == 0 {
            if full { state[scope] = String(now) }
            state["last:" + login.key] = String(now)
        }
        var holder = FileRecord(isSubagent: true)
        holder.context = state
        records[stateKey] = holder
        return Outcome(records: records, remaining: remaining)
    }

    static func isDue(_ record: FileRecord?, listed: String?, active: Double?, now: Double) -> Bool {
        guard let record else { return true }
        let mark = Mark(record)
        if let listed, listed != mark.listed { return true }
        if let active, active > mark.active + 1 { return true }
        return mark.recheck.map { $0 <= now } ?? false
    }

    /// A thread fetched in the middle of its work is looked at once more after it has settled, and now and
    /// then for as long as a day while its agent stays busy.
    static func recheck(after now: Double, active: Double, busy: Bool) -> Double? {
        let idle = max(0, now - active)
        let settle: TimeInterval = 1800
        if busy, idle < .day { return now + max(interval, idle / 2) }
        return idle < settle ? active + settle : nil
    }

    /// The threads changed since `since`, newest first, by when they last changed.
    private static func recentlyActive(_ cli: AmpCLI, since: Double?) async -> [String: Double] {
        var found: [String: Double] = [:]
        var query = "author:me"
        for _ in 0..<5 {
            let output = await cli.run(["threads", "search", query, "-n", String(searchLimit), "--json"], 30)
            guard AmpCLI.failure(output) == nil, let rows = rows(output) else { break }
            var oldest = Double.infinity
            for row in rows {
                guard let id = threadID(row["id"]), let active = JSONValue.date(row["updatedAt"])?.timeIntervalSince1970 else { continue }
                found[id] = max(found[id] ?? 0, active)
                oldest = min(oldest, active)
            }
            // The first fetch takes every listed thread anyway.
            guard let since, rows.count >= searchLimit, oldest > since - 3600, oldest.isFinite else { break }
            // Search goes by whole days.
            let next = "author:me before:" + Date(timeIntervalSince1970: oldest + .day).formatted(.iso8601.year().month().day())
            if next == query { break }
            query = next
        }
        return found
    }

    enum Fetched {
        case thread(AmpThread)
        case gone, failed
        /// Nothing else would come either: signed out or offline.
        case stop
    }

    private static func fetch(_ id: String, cli: AmpCLI) async -> Fetched {
        let output = await cli.run(["threads", "export", id], 120)
        switch AmpCLI.failure(output) {
        case nil: break
        case .gone: return .gone
        case .signedOut, .rateLimited: return .stop
        case .unreachable where output != nil: return .stop
        default: return .failed
        }
        guard let text = output?.text, let thread = AmpThread(Data(text.utf8), fallbackID: id), thread.id == id else { return .failed }
        return .thread(thread)
    }

    private static func rows(_ output: Command.Output?) -> [[String: Any]]? {
        guard let text = output?.text, let start = text.firstIndex(of: "[") else { return nil }
        let data = Data(text[start...].utf8)
        let parsed = (try? JSONSerialization.jsonObject(with: data)) ?? (try? JSONSerialization.jsonObject(with: AmpThread.mended(data)))
        return parsed as? [[String: Any]]
    }

    /// `T-` and a UUID. Anything else isn't handed to the CLI.
    static func threadID(_ value: Any?) -> String? {
        guard let id = value as? String, id.hasPrefix("T-"), id.count > 2, id.count < 80,
              id.dropFirst(2).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return id
    }
}
