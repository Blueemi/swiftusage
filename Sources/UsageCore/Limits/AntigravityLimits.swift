import Foundation

/// Antigravity's limits, as its `agy` CLI reports them with `agy usage` (1.5.22 and later): `agy` reads its
/// own login, renews it and asks Google, and the account is the one `agy login --status` names. `agy`
/// doesn't say the plan, so that's asked of Google with a login on this Mac for the same account.
///
/// Without an `agy` that can answer, the limits come from Google's Cloud Code API directly, signed in with
/// the logins the Antigravity app and `agy` keep: the keychain (`gemini` / `antigravity`, or
/// `antigravity-cli`) and `agy`'s `~/.gemini/jetski-standalone-oauth-token`. One Google account signed in
/// to both is one card. Access tokens last an hour; a new one is fetched with the login's refresh token,
/// which Google doesn't rotate, and kept in memory only, so the tools' own logins are never touched.
///
/// Paid plans answer with a summary of their shared pools (Gemini models, and Claude with GPT-OSS), each
/// with a five-hour and a weekly window. Other accounts list each model's quota instead; those are pooled
/// the same way, the window told by how far off its reset is, and the most used model in each speaks for
/// its pool.
public actor AntigravityLimits: LimitsSource {
    public nonisolated let provider = Provider.antigravity
    private static let hosts = ["https://daily-cloudcode-pa.googleapis.com", "https://cloudcode-pa.googleapis.com"]
    // Antigravity's own OAuth client, as it ships in every copy of the app and `agy`; Google doesn't treat
    // an installed app's secret as confidential.
    private static let clientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    private static let clientSecret = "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"
    private static let defaultClientVersion = "2.33.0"
    /// Google drops the paid tier and Gemini quota pools from answers to callers that don't look like a recent Antigravity.
    static let clientAgent = "antigravity/\(AntigravityLimits.clientVersion()) (aidev_client; os_type=darwin; arch=\(AntigravityLimits.architecture))"
    private static var architecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "amd64"
        #endif
    }
    private static let renew = "Open Antigravity or run `agy` to sign in again."

    static func clientVersion(app: URL = URL(fileURLWithPath: "/Applications/Antigravity.app")) -> String {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let installed = plist["CFBundleShortVersionString"] as? String,
              isVersion(installed, newerThan: defaultClientVersion)
        else { return defaultClientVersion }
        return installed
    }

    private static func isVersion(_ candidate: String, newerThan baseline: String) -> Bool {
        func parts(_ version: String) -> [Int]? {
            let split = version.split(separator: ".", omittingEmptySubsequences: false)
            guard split.count >= 2 else { return nil }
            var values: [Int] = []
            for component in split {
                guard !component.isEmpty, component.allSatisfy(\.isASCII), component.allSatisfy(\.isNumber),
                      let value = Int(component) else { return nil }
                values.append(value)
            }
            return values
        }
        guard let left = parts(candidate), let right = parts(baseline) else { return false }
        let count = max(left.count, right.count)
        for index in 0..<count {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a > b }
        }
        return false
    }

    /// Renewed access tokens, by the refresh token they came from.
    private var renewed: [String: (token: String, expires: Date, email: String?)] = [:]
    private var rejected: Set<String> = []
    private var plans: [String: String] = [:]
    private var weeklyResets: Set<Date> = []
    /// Whose each login is, by its refresh token's hash, as Google last said when renewing it, so the
    /// account's card keeps its ID through a reading that can't renew.
    private let emails: Remembered<String>

    public init() {
        self.init(emailsURL: Remembered<String>.inCaches("antigravity-accounts.json"))
    }

    init(emailsURL: URL) {
        emails = Remembered(emailsURL)
    }

    private func email(of refresh: String) -> String? {
        renewed[refresh]?.email ?? emails[refresh.sha256Prefix]
    }

    private func remember(_ email: String, of refresh: String) {
        emails.set(email, for: refresh.sha256Prefix)
    }

    struct Login: Equatable {
        var access: String?
        var refresh: String?
        var expires: Date?
        var email: String?
    }

    /// A working access token for a login, and whose it is.
    struct Session {
        var token: String?
        var email: String?
        var problem: String?
    }

    /// Antigravity's CLI, which keeps and renews its own login and asks Google for the quota itself.
    struct Agy: Sendable {
        /// Runs `agy` with these arguments; nil when it couldn't be run to its end.
        var run: @Sendable ([String]) async -> Command.Output?

        /// The `agy` on this Mac: where its installer puts it, else Homebrew's folders.
        static func installed(home: URL = .home) -> Agy? {
            let places = [home.appendingPathComponent(".local/bin/agy").path, "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            guard let path = places.first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
            let url = URL(fileURLWithPath: path)
            return Agy { arguments in
                // Its log goes nowhere, so a reading every few minutes doesn't leave a file behind each time,
                // and it doesn't update itself in the middle of one.
                await Command.run(url, ["--log-file", "/dev/null"] + arguments, in: home,
                                  adding: ["AGY_CLI_DISABLE_AUTO_UPDATE": "1"], timeout: 30)
            }
        }

        /// The pools `agy usage` reports. Nil when it can't say: an `agy` from before the command, one
        /// that isn't signed in, or Google out of reach.
        func usage() async -> [LimitMeter]? {
            guard let output = await run(["usage", "--json"]), output.status == 0 else { return nil }
            return AntigravityLimits.usageMeters(output.text)
        }

        /// The email address `agy` is signed in as.
        func account() async -> String? {
            guard let output = await run(["login", "--status"]), output.status == 0 else { return nil }
            return AntigravityLimits.signedInAccount(output.text)
        }
    }

    public func fetch() async -> [AccountLimits] {
        await fetch(home: .home, keychain: Keychain.password, agy: Agy.installed())
    }

    func fetch(home: URL = .home, keychain: @Sendable (Keychain.Item) -> Keychain.Reading = Keychain.password, agy: Agy? = nil) async -> [AccountLimits] {
        let (logins, waitingOn) = Self.logins(home: home, keychain: keychain)
        // `agy` reads its login from these keychain items too, so it isn't run while reading them would make
        // macOS ask; the card asks instead.
        if let agy, waitingOn == nil, let card = await read(agy, logins: logins) { return [card] }
        var results: [AccountLimits] = []
        var served: Set<String> = []
        for login in logins {
            // Renewing names the account, which tells one person's two logins from two people's. Another
            // login for an account is asked only while none of its readings has worked.
            let session = await session(for: login)
            let id = "antigravity:" + (session.email?.lowercased() ?? (login.refresh ?? login.access ?? "").sha256Prefix)
            guard !served.contains(id) else { continue }
            let reading = await limits(session, id: id, provider: provider)
            if reading.hasValues { served.insert(id) }
            results.append(reading)
        }
        results = LimitsSources.merged(results)
        if let item = waitingOn {
            let id = "antigravity:keychain"
            Keychain.wait(id, on: item)
            results.append(AccountLimits(id: id, provider: provider, problem: "To see these limits, allow access to Antigravity's login and choose Always Allow.",
                                         action: .allowKeychain))
        }
        return results
    }

    /// The card of the account `agy` is signed in to, with the pools `agy usage` reports. Nil when `agy`
    /// can't say, and the logins are read from Google directly instead.
    private func read(_ agy: Agy, logins: [Login]) async -> AccountLimits? {
        guard let meters = await agy.usage(), !meters.isEmpty else { return nil }
        let signedIn = await agy.account()
        // The plan, from a login on this Mac for the same account.
        var email = signedIn
        var plan: String?
        for login in logins {
            let session = await session(for: login)
            guard let token = session.token, signedIn == nil || session.email?.lowercased() == signedIn?.lowercased() else { continue }
            email = email ?? session.email
            plan = await self.plan(token: token)
            break
        }
        return AccountLimits(id: "antigravity:" + (email?.lowercased() ?? "agy"), provider: provider, account: email, plan: plan, meters: meters)
    }

    /// Every login on this Mac: the app's keychain item, `agy`'s, then `agy`'s file. With the first keychain
    /// item that needs the person's permission.
    static func logins(home: URL = .home, keychain: (Keychain.Item) -> Keychain.Reading = Keychain.password) -> (logins: [Login], waitingOn: Keychain.Item?) {
        var logins: [Login] = []
        var waitingOn: Keychain.Item?
        for account in ["antigravity", "antigravity-cli"] {
            let item = Keychain.Item(service: "gemini", account: account)
            switch keychain(item) {
            case .password(let raw):
                if let login = login(raw), !logins.contains(login) { logins.append(login) }
            case .needsPermission:
                waitingOn = waitingOn ?? item
            case .missing:
                break
            }
        }
        let file = home.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
        if let raw = try? String(contentsOf: file, encoding: .utf8), let login = login(raw), !logins.contains(login) { logins.append(login) }
        return (logins, waitingOn)
    }

    /// A renewed token when the login can renew, kept until it nears expiry; else the login's own while it lasts.
    func session(for login: Login, renew: (@Sendable (String) async -> Renewal)? = nil) async -> Session {
        let soon = Date().addingTimeInterval(60)
        let own = login.access.flatMap { (login.expires ?? .distantFuture) > soon ? $0 : nil }
        guard let refresh = login.refresh else {
            return own.map { Session(token: $0, email: login.email) } ?? Session(email: login.email, problem: "Login expired. \(Self.renew)")
        }
        let knownEmail = email(of: refresh) ?? login.email
        if rejected.contains(refresh.sha256Prefix) {
            return Session(email: knownEmail, problem: "Login expired. \(Self.renew)")
        }
        if let cached = renewed[refresh], cached.expires > soon { return Session(token: cached.token, email: cached.email ?? login.email) }
        let outcome: Renewal = if let renew { await renew(refresh) } else { await renewToken(refresh) }
        switch outcome {
        case .renewed(let token, let expires, let named):
            let email = named ?? knownEmail
            renewed[refresh] = (token, expires, email)
            if let email { remember(email, of: refresh) }
            return Session(token: token, email: email)
        case .rejected:
            rejected.insert(refresh.sha256Prefix)
            return Session(email: knownEmail, problem: "Login expired. \(Self.renew)")
        case .unavailable:
            return own.map { Session(token: $0, email: knownEmail) } ?? Session(email: knownEmail, problem: "Couldn't reach Google.")
        }
    }

    func limits(_ session: Session, id: String, provider: Provider) async -> AccountLimits {
        guard let token = session.token else {
            return .failed(id, provider, account: session.email, session.problem ?? "Login expired. \(Self.renew)")
        }
        switch await read(token: token) {
        case .success(var result):
            guard result.hasValues else {
                return .failed(id, provider, account: session.email, plan: result.plan, "Google's quota service sent no limits the app knows.")
            }
            result.id = id
            result.provider = provider
            result.account = session.email
            return result
        case .unavailable:
            return .failed(id, provider, account: session.email, "Google's quota service is unavailable right now.")
        case .rejected:
            return .failed(id, provider, account: session.email, "Google didn't accept this login. \(Self.renew)")
        }
    }

    private enum Reading {
        case success(AccountLimits)
        case rejected
        case unavailable
    }

    private func read(token: String) async -> Reading {
        let headers = ["Authorization": "Bearer " + token, "Accept": "application/json", "User-Agent": Self.clientAgent]
        // The summary, from both hosts: daily and prod keep separate quota ledgers, and one can leave out a
        // pool the other has.
        var bodies: [[String: Any]] = []
        var rejected = false
        for host in Self.hosts {
            guard let response = await HTTP.post(host + "/v1internal:retrieveUserQuotaSummary", headers: headers, json: [String: Any]()) else { continue }
            if response.ok, let body = response.json, let groups = body["groups"] as? [[String: Any]], !groups.isEmpty {
                bodies.append(body)
            } else if response.status == 401 {
                rejected = true
            }
        }
        let summary = Self.summaryMeters(bodies)
        if !summary.isEmpty {
            return .success(AccountLimits(id: "", provider: provider, plan: await plan(token: token), meters: summary))
        }
        if rejected { return .rejected }

        // Accounts without the summary (free ones, and older builds) list each model's quota.
        var fallback: [LimitMeter]?
        for host in Self.hosts {
            guard let response = await HTTP.post(host + "/v1internal:fetchAvailableModels", headers: headers, json: [String: Any]()) else { continue }
            switch response.status {
            case 200..<300:
                guard let models = response.json?["models"] as? [String: Any] else { continue }
                let now = Date()
                weeklyResets = weeklyResets.union(Self.weeklyResets(in: models, now: now)).filter { $0 > now }
                let meters = Self.modelMeters(models, now: now, weeklyResets: weeklyResets)
                if meters.contains(where: { $0.used > 0 }) {
                    return .success(AccountLimits(id: "", provider: provider, plan: await plan(token: token), meters: meters))
                }
                if fallback == nil || (fallback!.isEmpty && !meters.isEmpty) { fallback = meters }
            case 401, 403:
                rejected = true
            default:
                continue
            }
        }
        if let fallback {
            return .success(AccountLimits(id: "", provider: provider, plan: await plan(token: token), meters: fallback))
        }
        return rejected ? .rejected : .unavailable
    }

    /// The plan, looked up once per access token: the Google One tier, else the tier's own name.
    private func plan(token: String) async -> String? {
        if let plan = plans[token] { return plan }
        let headers = ["Authorization": "Bearer " + token, "Accept": "application/json", "User-Agent": Self.clientAgent]
        let body: [String: Any] = ["metadata": ["ideType": "ANTIGRAVITY", "platform": "PLATFORM_UNSPECIFIED", "pluginType": "GEMINI"]]
        for host in Self.hosts {
            guard let answer = await HTTP.post(host + "/v1internal:loadCodeAssist", headers: headers, json: body)?.json,
                  let plan = Self.plan(paid: answer["paidTier"] as? [String: Any], current: answer["currentTier"] as? [String: Any])
            else { continue }
            plans[token] = plan
            return plan
        }
        return nil
    }

    enum Renewal {
        case renewed(String, Date, String?)
        case rejected
        case unavailable
    }

    private func renewToken(_ refresh: String) async -> Renewal {
        let form = ["client_id": Self.clientID, "client_secret": Self.clientSecret, "refresh_token": refresh, "grant_type": "refresh_token"]
        guard let response = await HTTP.postForm("https://oauth2.googleapis.com/token", form: form) else { return .unavailable }
        switch response.status {
        case 200..<300:
            guard let body = response.json, let token = body["access_token"] as? String else { return .unavailable }
            let lifetime = JSONValue.number(body["expires_in"]) ?? 3600
            let email = (body["id_token"] as? String).flatMap(JWT.claims)?["email"] as? String
            return .renewed(token, Date().addingTimeInterval(lifetime), email)
        case 400, 401:
            // Google refusing the login itself; anything else (a captive portal's redirect, a proxy) may pass.
            return .rejected
        default:
            return .unavailable
        }
    }

    // MARK: - Reading the answers

    /// The keychain value: `go-keyring-base64:` and base64 of `{"token": {"access_token", "refresh_token",
    /// "expiry"}}`, or that JSON as is, or a bare token.
    static func login(_ raw: String) -> Login? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("go-keyring-base64:"), let data = Data(base64Encoded: String(text.dropFirst(18))), let decoded = String(data: data, encoding: .utf8) {
            text = decoded
        }
        guard let object = JSONValue.object(Data(text.utf8)) else {
            return text.isEmpty ? nil : Login(access: text.replacingOccurrences(of: "Bearer ", with: ""))
        }
        let token = object["token"] as? [String: Any] ?? object
        let email = (object["id_token_email"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let login = Login(access: token["access_token"] as? String, refresh: token["refresh_token"] as? String, expires: JSONValue.date(token["expiry"]), email: email)
        return login.access == nil && login.refresh == nil ? nil : login
    }

    /// `agy usage --json`'s pools: Google's summary, under `command.data` and in snake case. Nil when the
    /// output isn't that answer.
    static func usageMeters(_ text: String) -> [LimitMeter]? {
        // One JSON object, though a line printed before it (a notice, say) is let pass.
        let lines = text.split(whereSeparator: \.isNewline).reversed().map(String.init).filter { $0.hasPrefix("{") }
        guard let answer = ([text] + lines).lazy.compactMap({ JSONValue.object(Data($0.utf8)) }).first,
              let data = (answer["command"] as? [String: Any])?["data"] as? [String: Any],
              data["groups"] is [[String: Any]] else { return nil }
        return summaryMeters([data])
    }

    /// The email address in `agy login --status`'s "Signed in as a@b.c (Google OAuth).". Nil for a sign-in
    /// that isn't a Google account's, such as pay-as-you-go.
    static func signedInAccount(_ text: String) -> String? {
        let prefix = "Signed in as "
        guard let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(prefix) }) else { return nil }
        var name = line.dropFirst(prefix.count)
        if let method = name.range(of: " (") { name = name[..<method.lowerBound] }
        if name.hasSuffix(".") { name = name.dropLast() }
        let email = name.trimmingCharacters(in: .whitespaces)
        return email.contains("@") && !email.contains(" ") ? email : nil
    }

    /// The four shared buckets, matched by their exact IDs, and Gemini 4 Argon's own weekly quota, from
    /// Google's answer (`bucketId`, `remainingFraction`) or `agy`'s (`id`, `remaining_fraction`). The
    /// first answer with a bucket wins, unless it is untouched and a later host reports usage.
    static func summaryMeters(_ bodies: [[String: Any]]) -> [LimitMeter] {
        let buckets: [(id: String, label: String, period: TimeInterval)] = [
            ("gemini-5h", "Gemini Session", 5 * .hour), ("gemini-weekly", "Gemini Weekly", .week),
            ("3p-5h", "Claude Session", 5 * .hour), ("3p-weekly", "Claude Weekly", .week),
        ]
        var found: [String: (meter: LimitMeter, remaining: Double)] = [:]
        var argon: (meter: LimitMeter, remaining: Double)?
        for body in bodies {
            for group in body["groups"] as? [[String: Any]] ?? [] {
                let isArgon = (group["displayName"] ?? group["name"]) as? String == "Gemini 4 Argon"
                for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                    // A bucket without a fraction is left out rather than guessed at.
                    guard let rawLeft = JSONValue.number(bucket["remainingFraction"] ?? bucket["remaining_fraction"]),
                          bucket["disabled"] as? Bool != true else { continue }
                    let left = min(max(rawLeft, 0), 1)
                    let reset = JSONValue.date(bucket["resetTime"] ?? bucket["reset_time"])
                    let used = ((1 - left) * 100).rounded()
                    if isArgon {
                        if bucket["window"] as? String == "weekly", argon == nil || (argon!.remaining >= 1 && left < 1) {
                            argon = (.percent("argon-weekly", "Argon Weekly", used: used, resetsAt: reset, period: .week), left)
                        }
                    } else if let id = (bucket["bucketId"] ?? bucket["id"]) as? String, let spec = buckets.first(where: { $0.id == id }),
                              found[id] == nil || (found[id]!.remaining >= 1 && left < 1) {
                        found[id] = (.percent(spec.id, spec.label, used: used, resetsAt: reset, period: spec.period), left)
                    }
                }
            }
        }
        var meters = buckets.compactMap { found[$0.id]?.meter }
        if let argon { meters.insert(argon.meter, at: meters.firstIndex { $0.id.hasPrefix("3p") } ?? meters.endIndex) }
        return meters
    }

    /// Per-model quotas pooled into Gemini and the rest, each split into five-hour and weekly windows by
    /// how far off the model's reset is. Zero values are left out of the answer, so a quota without a
    /// fraction is used up; a model without a quota has no limit and is skipped.
    static func modelMeters(_ models: [String: Any], now: Date = Date(), weeklyResets: Set<Date> = []) -> [LimitMeter] {
        var pools: [String: (label: String, period: TimeInterval, used: Double, reset: Date?)] = [:]
        for (key, value) in models {
            guard let model = value as? [String: Any], model["isInternal"] as? Bool != true,
                  let name = (model["displayName"] as? String) ?? (model["label"] as? String), !name.isEmpty,
                  let quota = model["quotaInfo"] as? [String: Any] else { continue }
            // Argon's window isn't said here, so it's left to the summary.
            guard !name.lowercased().contains("argon"), !key.lowercased().contains("argon") else { continue }
            let left = min(max(JSONValue.number(quota["remainingFraction"]) ?? 0, 0), 1)
            let reset = JSONValue.date(quota["resetTime"])
            let weekly = reset.map { $0.timeIntervalSince(now) > 5 * .hour + 600 || weeklyResets.contains($0) } ?? false
            let gemini = name.lowercased().contains("gemini")
            let id = (gemini ? "gemini" : "3p") + (weekly ? "-weekly" : "-5h")
            let label = (gemini ? "Gemini" : "Claude") + (weekly ? " Weekly" : " Session")
            let used = ((1 - left) * 100).rounded()
            if let pool = pools[id], pool.used >= used { continue }
            pools[id] = (label, weekly ? .week : 5 * .hour, used, reset)
        }
        return ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"].compactMap { id in
            pools[id].map { LimitMeter.percent(id, $0.label, used: $0.used, resetsAt: $0.reset, period: $0.period) }
        }
    }

    static func weeklyResets(in models: [String: Any], now: Date) -> Set<Date> {
        var resets: Set<Date> = []
        for (key, value) in models {
            guard let model = value as? [String: Any], model["isInternal"] as? Bool != true,
                  let name = (model["displayName"] as? String) ?? (model["label"] as? String), !name.isEmpty,
                  let quota = model["quotaInfo"] as? [String: Any],
                  !name.lowercased().contains("argon"), !key.lowercased().contains("argon"),
                  let reset = JSONValue.date(quota["resetTime"]), reset.timeIntervalSince(now) > 5 * .hour + 600 else { continue }
            resets.insert(reset)
        }
        return resets
    }

    /// Google One's tiers by ID, else the tier's name: `Google AI Pro` → `Pro`, the free tier → `Free`.
    static func plan(paid: [String: Any]?, current: [String: Any]?) -> String? {
        let known = ["g1-pro-tier": "Pro", "g1-ultra-tier": "Ultra", "g1-ultra-lite-tier": "Ultra Lite", "free-tier": "Free"]
        for tier in [paid, current] {
            if let id = tier?["id"] as? String, let plan = known[id] { return plan }
        }
        guard let name = (paid?["name"] ?? current?["name"]) as? String, !name.isEmpty else { return nil }
        return name.hasPrefix("Google AI ") ? String(name.dropFirst(10)) : name
    }
}
