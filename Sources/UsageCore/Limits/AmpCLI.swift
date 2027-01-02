import Foundation

/// Amp's command-line tool, which keeps and renews its own login. Its limits and its threads are both
/// asked through it, so the login itself is never read.
struct AmpCLI: Sendable {
    /// Runs `amp` with these arguments for at most so many seconds; nil when it couldn't be run to its end.
    var run: @Sendable ([String], TimeInterval) async -> Command.Output?

    /// The login `amp` has saved.
    struct Login: Sendable, Equatable {
        /// Nil for a login that doesn't say whose it is.
        var email: String?
        /// What tells this login from another, without its secret.
        var key: String
    }

    enum Failure: Equatable {
        case signedOut, unreachable, rateLimited
        /// The tool doesn't know the command: an older `amp`, or another program of that name.
        case unsupported
        case gone
        case other
    }

    static var dataFolder: URL {
        (URL.environment("XDG_DATA_HOME") ?? .home.appendingPathComponent(".local/share")).appendingPathComponent("amp")
    }

    /// The `amp` on this Mac and the login it has saved. Nil without both.
    static func signedIn() -> (cli: AmpCLI, login: Login)? {
        guard let login = login(in: dataFolder), let cli = installed() else { return nil }
        return (cli, login)
    }

    /// Newer versions list their accounts in `accounts.json`; older ones kept an API key in `secrets.json`,
    /// which can outlive the account it was taken over for.
    static func login(in folder: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Login? {
        if let key = environment["AMP_API_KEY"], !key.isEmpty { return Login(key: "key:" + key.sha256Prefix) }
        let file = folder.appendingPathComponent("accounts.json")
        var handled: Set<String> = []
        if FileManager.default.fileExists(atPath: file.path) {
            // A layout this build doesn't know is left for `amp` to judge.
            guard let saved = JSONValue.object(file: file), let accounts = saved["accounts"] as? [[String: Any]] else {
                return Login(key: "accounts")
            }
            let active = saved["active"] as? [String: Any] ?? [:]
            let chosen = accounts.first { account in
                guard let server = account["serverURL"] as? String, let user = account["userID"] as? String else { return false }
                return active[server] as? String == user
            } ?? accounts.first
            if let chosen {
                let email = SavedLogin.text(chosen["email"])
                return Login(email: email, key: SavedLogin.text(chosen["userID"]) ?? email ?? "accounts")
            }
            if saved["legacyDisabled"] as? Bool == true { return nil }
            handled = Set((saved["legacyHandled"] as? [String: Any] ?? [:]).filter { $0.value as? Bool == true }.keys)
        }
        let secrets = JSONValue.object(file: folder.appendingPathComponent("secrets.json")) ?? [:]
        let servers = secrets.compactMap { name, value -> String? in
            guard name.hasPrefix("apiKey@"), SavedLogin.text(value) != nil else { return nil }
            let server = String(name.dropFirst("apiKey@".count))
            return handled.contains(server) ? nil : server
        }
        return servers.min().map { Login(key: "legacy:" + $0) }
    }

    /// The newest copy where its installer puts it or in the usual folders for command-line tools.
    static func installed(home: URL = .home, environment: [String: String] = ProcessInfo.processInfo.environment) -> AmpCLI? {
        let own = [environment["AMP_HOME"].flatMap { $0.isEmpty ? nil : $0 + "/bin" }, home.path + "/.amp/bin"].compactMap { $0 }
        let shared = [".local/bin", "bin", ".bin", ".npm-global/bin", ".bun/bin", ".volta/bin"].map { home.path + "/" + $0 }
            + ["/opt/homebrew/bin", "/usr/local/bin"]
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        guard let tool = choose(in: own + shared + path) else { return nil }
        let folder = (tool as NSString).deletingLastPathComponent
        let added = [
            // A reading every few minutes leaves no trace in its log, and doesn't update it on the way.
            "AMP_LOG_FILE": "/dev/null", "AMP_SKIP_UPDATE_CHECK": "1", "NO_COLOR": "1",
            // A copy installed with npm may need the `node` beside it.
            "PATH": ([folder, "/opt/homebrew/bin", "/usr/local/bin"] + path + ["/usr/bin", "/bin"]).joined(separator: ":"),
        ]
        let url = URL(fileURLWithPath: tool)
        return AmpCLI { arguments, timeout in
            await Command.run(url, arguments, in: home, adding: added, timeout: timeout, keepingErrors: true)
        }
    }

    /// Homebrew's `amp` is a text editor, so copies of that are passed over.
    static func choose(in folders: [String]) -> String? {
        var newest: (path: String, modified: Double)?
        for folder in folders {
            let path = folder + "/amp"
            guard FileManager.default.isExecutableFile(atPath: path), let info = TranscriptInfo.of(path),
                  info.modified > newest?.modified ?? -.infinity,
                  !URL(fileURLWithPath: path).resolvingSymlinksInPath().path.contains("/Cellar/amp/") else { continue }
            newest = (path, info.modified)
        }
        return newest?.path
    }

    /// Why a run failed; nil when it worked.
    static func failure(_ output: Command.Output?) -> Failure? {
        guard let output else { return .unreachable }
        guard output.status != 0 else { return nil }
        let said = (output.errors + "\n" + output.text.prefix(2000)).lowercased()
        func has(_ phrases: String...) -> Bool { phrases.contains { said.contains($0) } }
        if has("unknown command", "unknown option", "unrecognized", "invalid option", "unexpected argument") { return .unsupported }
        if has("does not exist", "invalid thread") { return .gone }
        if has("cannot reach", "are you offline", "internet connection", "timed out", "fetch failed") { return .unreachable }
        if has("rate limit", "too many requests") { return .rateLimited }
        if has("amp login", "api key", "log in again", "not signed in", "not logged in", "authentication failed", "unauthorized") { return .signedOut }
        return .other
    }
}
