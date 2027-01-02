import Foundation

/// Amp keeps its threads on its servers, so they're fetched through its CLI (`AmpSync`). Older versions
/// also kept them on this Mac, in `~/.local/share/amp/threads/T-*.json`, and those are read
/// too. A thread found more than once counts once.
public actor AmpSource: UsageSource {
    public nonisolated let provider = Provider.amp
    private nonisolated let root: URL
    private nonisolated let server: AmpSync?
    private var local: [String: (info: TranscriptInfo, thread: AmpThread)] = [:]
    private var fetched: [String: FileRecord]?
    private var fetch: Task<Void, Never>?
    private var fetchedAt: Date?
    private var dirty = false

    /// Posted by the source when a fetch of Amp's threads brought something new, so Amp is read again.
    public static let serverUsageDidChange = Notification.Name("AmpSource.serverUsageDidChange")

    public init(root: URL = AmpSource.defaultRoot, server: AmpSync? = nil) {
        self.root = root
        self.server = server
    }

    public static var defaultRoot: URL {
        (URL.environment("AMP_DATA_DIR") ?? AmpCLI.dataFolder).appendingPathComponent("threads")
    }

    public nonisolated var watchedPaths: [String] { [root.path] }

    public func refresh(progress: (@Sendable (ScanProgress) -> Void)? = nil) async -> UsageData {
        let files = TranscriptFolders.files(in: root, depth: 0) { $0.hasPrefix("T-") && $0.hasSuffix(".json") }
        local = local.filter { files[$0.key] != nil }
        for (name, info) in files {
            if let old = local[name]?.info, old.inode == info.inode, old.size == info.size, old.modified == info.modified { continue }
            // Each update replaces the whole file; one caught half written keeps what it had.
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: info.path)),
                  let thread = AmpThread(data, fallbackID: String(name.dropLast(".json".count))) else { continue }
            local[name] = (info, thread)
        }
        if let server {
            if fetched == nil { fetched = server.load() }
            if fetch == nil, fetchedAt.map({ Date().timeIntervalSince($0) >= AmpSync.interval }) ?? true {
                fetchedAt = Date()
                fetch = Task { await fetchThreads(server) }
            }
            if server.waits, let fetch { await fetch.value }
        }
        return aggregate()
    }

    private func fetchThreads(_ server: AmpSync) async {
        defer { fetch = nil }
        guard let (cli, login) = server.connect() else { return }
        let before = fetched ?? [:]
        let outcome = await AmpSync.update(before, cli: cli, login: login, now: Date().timeIntervalSince1970,
                                           budget: server.waits ? AmpSync.waitingBudget : nil) { [weak self] partial in
            await self?.keep(partial)
        }
        guard !Task.isCancelled else { return }
        keep(outcome.records)
        if server.waits, outcome.remaining > 0 {
            FileHandle.standardError.write(Data("\(outcome.remaining) Amp threads weren't fetched in time. The app fetches them in the background.\n".utf8))
        }
    }

    private func keep(_ records: [String: FileRecord]) {
        guard !Task.isCancelled, records != fetched else { return }
        let changed = records.contains { $0.key != AmpSync.stateKey && fetched?[$0.key] != $0.value }
        fetched = records
        dirty = true
        save()
        if changed { NotificationCenter.default.post(name: Self.serverUsageDidChange, object: self) }
    }

    private func aggregate() -> UsageData {
        var threads: [String: (length: Int, record: FileRecord)] = [:]
        func offer(_ id: String, _ length: Int, _ record: FileRecord) {
            if let kept = threads[id], (kept.length, kept.record.usage.count) >= (length, record.usage.count) { return }
            threads[id] = (length, record)
        }
        for (id, record) in fetched ?? [:] where id != AmpSync.stateKey { offer(id, AmpSync.Mark(record).length, record) }
        for name in local.keys.sorted() {
            if let thread = local[name]?.thread { offer(thread.id, thread.length, thread.record) }
        }

        var data = UsageData()
        var messages: Set<UInt64> = [], responses: Set<UInt64> = []
        for id in threads.keys.sorted() {
            guard let record = threads[id]?.record, let start = record.sessionStart else { continue }
            data.transcriptCount += 1
            data.sessionStarts.append(start)
            for (key, bucket) in record.messages where messages.insert(key).inserted { data.messageBuckets[bucket, default: 0] += 1 }
            for (key, usage) in record.usage where responses.insert(key).inserted { data.usage.append(usage) }
        }
        return data
    }

    public func rebuild(progress: (@Sendable (ScanProgress) -> Void)? = nil) async -> UsageData {
        if let fetch {
            fetch.cancel()
            await fetch.value
        }
        local = [:]
        fetched = [:]
        fetchedAt = nil
        dirty = true
        save()
        return await refresh(progress: progress)
    }

    public func save() {
        guard dirty, let server, let fetched else { return }
        server.save(fetched)
        dirty = false
    }
}
