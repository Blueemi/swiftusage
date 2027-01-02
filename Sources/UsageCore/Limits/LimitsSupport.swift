import CryptoKit
import Foundation
import Synchronization

/// JSON over HTTPS for the usage APIs. Each request stands alone: no cookies, no cache.
enum HTTP {
    struct Response {
        var status: Int
        var headers: [String: String]
        var data: Data

        var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
        var ok: Bool { (200..<300).contains(status) }

        /// `Retry-After` as seconds from now, whether sent as seconds or as a date.
        var retryAfter: TimeInterval? { retryAfter() }

        func retryAfter(now: Date = HTTP.now()) -> TimeInterval? {
            guard let value = headers["retry-after"] else { return nil }
            if let seconds = Double(value) { return seconds }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            return formatter.date(from: value).map { $0.timeIntervalSince(now) }
        }
    }

    @TaskLocal static var transport: (@Sendable (URLRequest) async -> Response?)?
    @TaskLocal static var now: @Sendable () -> Date = Date.init

    private struct Cooldown {
        var until: Date
        var wait: TimeInterval
    }

    private static let cooldowns = Mutex<[String: Cooldown]>([:])
    /// When a request last got an answer, and when one last got none.
    private static let outcomes = Mutex<(answered: Date, unanswered: Date)>((.distantPast, .distantPast))

    /// Whether requests since `start` went unanswered and none was answered, as when the network isn't up.
    static func reachedNothing(since start: Date) -> Bool {
        outcomes.withLock { $0.unanswered >= start && $0.answered < start }
    }

    private final class SameOriginRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            if let original = task.originalRequest?.url, let target = request.url,
               let scheme = original.scheme?.lowercased(), let host = original.host?.lowercased(),
               scheme == target.scheme?.lowercased(), host == target.host?.lowercased(),
               original.port == target.port {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpAdditionalHeaders = ["User-Agent": "swiftusage/1.0"]
        // The per-request timeout only bounds the silence between packets; a body that trickles in would
        // otherwise hold every later reading behind it.
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration, delegate: SameOriginRedirects(), delegateQueue: nil)
    }()

    static func get(_ url: String, headers: [String: String] = [:], timeout: TimeInterval = 15) async -> Response? {
        await send(url, method: "GET", headers: headers, body: nil, timeout: timeout)
    }

    static func post(_ url: String, headers: [String: String] = [:], json: Any, timeout: TimeInterval = 15) async -> Response? {
        var headers = headers
        headers["Content-Type"] = "application/json"
        return await send(url, method: "POST", headers: headers, body: try? JSONSerialization.data(withJSONObject: json), timeout: timeout)
    }

    static func postForm(_ url: String, form: [String: String], timeout: TimeInterval = 15) async -> Response? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = form.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
        return await send(url, method: "POST", headers: ["Content-Type": "application/x-www-form-urlencoded"], body: Data(body.utf8), timeout: timeout)
    }

    /// Nil when the request never got an answer (offline, timed out).
    private static func send(_ url: String, method: String, headers: [String: String], body: Data?, timeout: TimeInterval) async -> Response? {
        guard let url = URL(string: url) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let key = "\(url.host?.lowercased() ?? "")|\((request.value(forHTTPHeaderField: "Authorization") ?? "").sha256Prefix)|\((request.value(forHTTPHeaderField: "Cookie") ?? "").sha256Prefix)"
        let start = now()
        if let until = cooldowns.withLock({ $0[key]?.until }), until > start {
            return Response(status: 429, headers: ["retry-after": String(Int(until.timeIntervalSince(start).rounded(.up)))], data: Data())
        }
        let response: Response?
        if let transport {
            response = await transport(request)
        } else if let (data, raw) = try? await session.data(for: request), let http = raw as? HTTPURLResponse {
            var lowered: [String: String] = [:]
            for (name, value) in http.allHeaderFields {
                if let name = name as? String, let value = value as? String { lowered[name.lowercased()] = value }
            }
            response = Response(status: http.statusCode, headers: lowered, data: data)
        } else {
            response = nil
        }
        let current = now()
        outcomes.withLock { outcomes in
            if response == nil { outcomes.unanswered = current } else { outcomes.answered = current }
        }
        guard let response else { return nil }
        cooldowns.withLock { cooldowns in
            if response.status == 429 {
                let base = response.retryAfter(now: current).flatMap { $0 > 0 ? $0 : nil } ?? 300
                let wait = min(max(base, (cooldowns[key]?.wait ?? 0) * 2), .hour)
                cooldowns[key] = Cooldown(until: current.addingTimeInterval(wait), wait: wait)
            } else {
                cooldowns[key] = nil
            }
        }
        return response
    }
}

/// Config folders a tool was pointed to through the environment, such as `CLAUDE_CONFIG_DIR`. The app only
/// sees one when it's opened from a shell that sets it, so each is remembered: a login found there once is
/// still read after the app is opened from Finder. Folders that are gone are forgotten.
enum EnvironmentFolders {
    /// Every folder `$name` has named on this Mac, as written, the current one first.
    static func seen(_ name: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                     defaults: UserDefaults = .standard) -> [String] {
        let key = "environmentFolders." + name
        let saved = defaults.stringArray(forKey: key) ?? []
        var unique: Set<String> = []
        let folders = ([environment[name] ?? ""] + saved).filter { written in
            var isFolder: ObjCBool = false
            return !written.isEmpty && unique.insert(written).inserted
                && FileManager.default.fileExists(atPath: (written as NSString).expandingTildeInPath, isDirectory: &isFolder) && isFolder.boolValue
        }
        if folders != saved { defaults.set(folders, forKey: key) }
        return folders
    }
}

/// A coding agent's own command-line tool, run for what it prints.
enum Command {
    struct Output: Sendable, Equatable {
        var status: Int32
        var text: String
        /// What it printed to stderr, when that was asked for.
        var errors = ""
    }

    /// What `url` printed to stdout and how it exited, run from `directory` with `environment` added to the
    /// app's. Nil when it couldn't start, or was still going after `timeout` seconds and was stopped.
    /// Stdout goes to a file rather than a pipe, so a helper the tool leaves running can't hold the reading
    /// open, and a large answer can't stall it. With `keepingErrors`, stderr is kept too.
    static func run(_ url: URL, _ arguments: [String], in directory: URL? = nil, adding environment: [String: String] = [:],
                    timeout: TimeInterval, keepingErrors: Bool = false) async -> Output? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("swiftusage-\(UUID().uuidString).out")
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let stdout = try? FileHandle(forWritingTo: file) else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        let errorFile = file.appendingPathExtension("err")
        var stderr: FileHandle?
        if keepingErrors, FileManager.default.createFile(atPath: errorFile.path, contents: nil, attributes: [.posixPermissions: 0o600]) {
            stderr = try? FileHandle(forWritingTo: errorFile)
        }
        defer { if keepingErrors { try? FileManager.default.removeItem(at: errorFile) } }
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr ?? FileHandle.nullDevice
        let finished = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let wait = Wait(continuation)
            process.terminationHandler = { _ in wait.end(finished: true) }
            do {
                try process.run()
            } catch {
                wait.end(finished: false)
                return
            }
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if wait.end(finished: false) { kill(pid, SIGTERM) }
            }
        }
        try? stdout.close()
        try? stderr?.close()
        guard finished else { return nil }
        var output = Output(status: process.terminationStatus, text: String(decoding: (try? Data(contentsOf: file)) ?? Data(), as: UTF8.self))
        if stderr != nil, let errors = try? Data(contentsOf: errorFile) { output.errors = String(decoding: errors.prefix(16_384), as: UTF8.self) }
        return output
    }

    /// Waiting for a process to exit, which ends once: when it exits or when its time is up.
    private final class Wait: Sendable {
        private let continuation: Mutex<CheckedContinuation<Bool, Never>?>

        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = Mutex(continuation)
        }

        /// Whether this call was the one that ended it.
        @discardableResult
        func end(finished: Bool) -> Bool {
            guard let continuation = continuation.withLock({ waiting in
                defer { waiting = nil }
                return waiting
            }) else { return false }
            continuation.resume(returning: finished)
            return true
        }
    }
}

extension Int {
    /// A server's number as a whole count, rounded toward zero; one past `Int`'s range saturates rather
    /// than trapping.
    public init(saturating value: Double) {
        self = value.isNaN ? 0 : value >= 0x1p63 ? .max : value <= -0x1p63 ? .min : Int(value)
    }
}

/// Lenient readers for the usage APIs' JSON, which sends numbers as numbers or strings depending on the
/// field and the day.
enum JSONValue {
    static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return number.doubleValue.isFinite ? number.doubleValue : nil
        }
        if let string = value as? String, let number = Double(string.trimmingCharacters(in: .whitespaces)), number.isFinite {
            return number
        }
        return nil
    }

    /// An ISO 8601 date, with or without fractional seconds, or epoch seconds or milliseconds.
    static func date(_ value: Any?) -> Date? {
        if let string = value as? String, let seconds = Timestamp.parse(string) {
            return Date(timeIntervalSince1970: seconds)
        }
        guard let number = number(value), number > 0,
              let seconds = Timestamp.seconds(number < 1e11 ? number : number / 1000) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    static func object(_ data: Data?) -> [String: Any]? {
        data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    static func object(file url: URL) -> [String: Any]? {
        object(try? Data(contentsOf: url))
    }
}

/// The claims of a JSON Web Token, unverified: enough to tell when it expires and whose it is.
enum JWT {
    static func claims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return JSONValue.object(Data(base64Encoded: base64))
    }

    static func expiry(_ token: String) -> Date? {
        JSONValue.number(claims(token)?["exp"]).map { Date(timeIntervalSince1970: $0) }
    }
}

extension String {
    /// The first 8 hex digits of the string's SHA-256.
    var sha256Prefix: String {
        SHA256.hash(data: Data(utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// `team_plus` → `Team Plus`.
    var titleCased: String {
        split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " })
            .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
            .joined(separator: " ")
    }
}

extension TimeInterval {
    static let hour: TimeInterval = 3600
    static let day: TimeInterval = 86_400
    static let week: TimeInterval = 604_800
}

extension LimitsSources {
    /// One reading per login, in order, except a login whose account an earlier login already read with
    /// values. Readings that share an ID are left to `merged`, which keeps the one with values.
    static func readings<Login>(of logins: [Login], id: (Login) -> String, read: (Login) async -> AccountLimits) async -> [AccountLimits] {
        var results: [AccountLimits] = []
        var served: Set<String> = []
        for login in logins where !served.contains(id(login)) {
            let reading = await read(login)
            if reading.hasValues { served.insert(reading.id) }
            results.append(reading)
        }
        return results
    }
}


/// What a limits source learned that a later reading may not be able to ask again, kept across launches in a
/// small JSON file in the app's cache folder: whose a login is, or what plan it was on.
final class Remembered<Value: Codable & Sendable & Equatable>: Sendable {
    private let url: URL
    /// Read from the file on first use.
    private let values = Mutex<[String: Value]?>(nil)

    init(_ url: URL) {
        self.url = url
    }

    static func inCaches(_ name: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("dev.tasteskill.UsageGraphs/" + name)
    }

    subscript(key: String) -> Value? {
        values.withLock { load(&$0)[key] }
    }

    func set(_ value: Value, for key: String) {
        values.withLock { values in
            var current = load(&values)
            guard current[key] != value else { return }
            current[key] = value
            values = current
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(current).write(to: url, options: .atomic)
        }
    }

    private func load(_ values: inout [String: Value]?) -> [String: Value] {
        if let values { return values }
        let loaded = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: Value].self, from: $0) } ?? [:]
        values = loaded
        return loaded
    }
}
