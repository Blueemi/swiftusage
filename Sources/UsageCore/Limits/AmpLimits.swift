import Foundation

/// Amp's allowances and balances, as `amp usage` prints them for the account its CLI is signed in to.
public struct AmpLimits: LimitsSource {
    public let provider = Provider.amp
    /// The ID of a card whose account isn't known.
    static let unnamed = "amp"

    public init() {}

    public func fetch() async -> [AccountLimits] {
        guard let (cli, login) = AmpCLI.signedIn() else { return [] }
        return await Self.fetch(cli, login: login)
    }

    static func fetch(_ cli: AmpCLI, login: AmpCLI.Login) async -> [AccountLimits] {
        let output = await cli.run(["usage"], 20)
        func failed(_ problem: String) -> [AccountLimits] {
            [.failed(id(login.email), .amp, account: login.email, problem)]
        }
        switch AmpCLI.failure(output) {
        case nil: return [limits(output?.text ?? "", account: login.email)]
        case .unsupported: return []
        case .signedOut: return failed("Login expired. Run `amp login` to renew it.")
        case .unreachable: return failed("Couldn't reach Amp.")
        case .rateLimited: return failed("Amp is limiting requests. Try again later.")
        case .gone, .other: return failed("`amp usage` is unavailable right now.")
        }
    }

    private static func id(_ account: String?) -> String {
        account.map { "amp:" + $0.lowercased().sha256Prefix } ?? unnamed
    }

    /// One line per allowance or balance, its label in Markdown bold in newer versions:
    ///
    ///     Signed in as me@example.com (me)
    ///     Amp Free: 61% remaining today (resets daily) - https://ampcode.com/settings
    ///     Amp Megawatt Tier: agent usage $18.57 of $20 remaining (93%), orb usage 737.6h of 750h a1.small
    ///       orb hours remaining (98%) - period 2026-11-09 to 2026-12-09, resets upon renewal in 29 days
    ///     Individual credits: $17.23 remaining (set up auto-reload to avoid running out) - …
    ///     Workspace acme: $5.33 remaining - …
    ///
    /// Subscriptions linked from other providers are left to those providers' cards.
    static func limits(_ text: String, account: String? = nil, now: Date = Date()) -> AccountLimits {
        let plain = text.replacing(#/\x{1B}\[[0-9;?]*[ -\/]*[@-~]/#, with: "").replacingOccurrences(of: "**", with: "")
        let lines = plain.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let login = lines.lazy.compactMap { $0.prefixMatch(of: #/Signed in as ([^\s(]+)/#).map { String($0.1) } }.first ?? account
        var card = AccountLimits(id: id(login), provider: .amp, account: login)
        var free = false, enterprise = false

        for line in lines {
            // What follows the balances explains how Amp charges.
            if line.hasPrefix("## ") { break }
            if let match = line.prefixMatch(of: #/Amp Free:\s*(.*)/#) {
                let body = match.1
                if let left = body.prefixMatch(of: #/([\d.]+)% remaining/#).flatMap({ number($0.1) }) {
                    // Amp doesn't say at what time of day it resets.
                    card.meters.append(.percent("amp-free", "Daily free", used: 100 - left, resetsAt: nil, period: .day))
                    free = true
                } else if let pool = body.prefixMatch(of: #/(-?\$-?[\d,.]+)\s*\/\s*(\$[\d,.]+) remaining/#),
                          let left = number(pool.1), let total = number(pool.2), total > 0 {
                    card.meters.append(LimitMeter(id: "amp-free", label: "Amp Free", used: max(0, total - left), limit: total, unit: .dollars))
                    free = true
                }
            } else if let match = line.prefixMatch(of: #/(?:Amp (.+?) (?:Tier|Subscription)|Subscription (.+?)):\s*(.*)/#) {
                card.plan = String(match.1 ?? match.2 ?? "")
                card.meters += tier(match.3, now: now)
            } else if let match = line.prefixMatch(of: #/(.+):\s*(-?\$-?[\d,.]+) remaining/#), let left = number(match.2) {
                let label = String(match.1)
                let value = (left < 0 ? "-" : "") + Format.dollars(abs(left))
                if label.lowercased() == "individual credits" {
                    card.notes.append(LimitNote(id: "credits", label: "Credits", value: value))
                } else if !card.notes.contains(where: { $0.id == "balance-" + label }) {
                    card.notes.append(LimitNote(id: "balance-" + label, label: workspace(label), value: value))
                }
            } else if let match = line.prefixMatch(of: #/(Workspace .+?):\s*(.*)/#) {
                let label = String(match.1)
                guard !card.notes.contains(where: { $0.id == "balance-" + label }) else { continue }
                if match.2.localizedCaseInsensitiveContains("enterprise") {
                    enterprise = true
                    card.notes.append(LimitNote(id: "balance-" + label, label: workspace(label), value: "Paid by enterprise"))
                } else {
                    // A wording this build doesn't know is still Amp's answer.
                    let said = match.2.split(separator: " - http").first.map(String.init) ?? ""
                    if !said.isEmpty, said.count <= 60 { card.notes.append(LimitNote(id: "balance-" + label, label: workspace(label), value: said)) }
                }
            }
        }
        if card.plan == nil { card.plan = enterprise ? "Enterprise" : free ? "Free" : nil }
        if !card.hasValues {
            return .failed(card.id, .amp, account: login, plan: card.plan, "`amp usage` reported no limits the app knows.")
        }
        return card
    }

    /// `Workspace acme` → `acme credits`.
    private static func workspace(_ label: String) -> String {
        label.hasPrefix("Workspace ") ? String(label.dropFirst("Workspace ".count)) + " credits" : label
    }

    /// A paid tier's agent and orb pools, which reset with its billing period.
    private static func tier(_ body: Substring, now: Date) -> [LimitMeter] {
        let (reset, period) = window(body, now: now)
        var meters: [LimitMeter] = []
        if let pool = body.firstMatch(of: #/agent usage (-?\$-?[\d,.]+) of (\$[\d,.]+) remaining/#),
           let left = number(pool.1), let total = number(pool.2), total > 0 {
            meters.append(LimitMeter(id: "agent", label: "Agent", used: max(0, total - left), limit: total, unit: .dollars,
                                     resetsAt: reset, period: period))
        }
        if let pool = body.firstMatch(of: #/orb usage ([\d,.]+)h of ([\d,.]+)h/#),
           let left = number(pool.1), let total = number(pool.2), total > 0 {
            meters.append(LimitMeter(id: "orb", label: "Orb hours", used: max(0, total - left), limit: total, unit: .count,
                                     resetsAt: reset, period: period))
        }
        // Older versions gave both as percentages only.
        if meters.isEmpty, let pools = body.firstMatch(of: #/([\d.]+)% (?:other|agent) usage and ([\d.]+)% orb usage remaining/#),
           let agent = number(pools.1), let orb = number(pools.2) {
            meters = [.percent("agent", "Agent", used: 100 - agent, resetsAt: reset, period: period),
                      .percent("orb", "Orb hours", used: 100 - orb, resetsAt: reset, period: period)]
        }
        return meters
    }

    /// When a tier resets and how long its period is. The period's dates are whole days, taken as UTC
    /// midnights. Once that midnight has passed and Amp still reports the same period, the reset is left
    /// open, as a passed one would read as unused.
    private static func window(_ body: Substring, now: Date) -> (Date?, TimeInterval?) {
        func day(_ text: Substring) -> Date? { Timestamp.parse(text + "T00:00:00Z").map(Date.init(timeIntervalSince1970:)) }
        if let dates = body.firstMatch(of: #/period (\d{4}-\d{2}-\d{2}) to (\d{4}-\d{2}-\d{2})/#),
           let start = day(dates.1), let end = day(dates.2), end > start {
            return end > now ? (end, end.timeIntervalSince(start)) : (nil, nil)
        }
        // Without dates there's only a rounded count of days, too coarse to judge the pace by.
        guard let left = body.firstMatch(of: #/(?:renewal|renews|resets|ends|expires) in (\d{1,4}) (hour|day|month)/#),
              let count = Double(left.1) else { return (nil, nil) }
        let unit: TimeInterval = left.2 == "hour" ? .hour : left.2 == "day" ? .day : 30 * .day
        let reset = now.timeIntervalSince1970 + count * unit
        // Rounded, so that readings minutes apart agree.
        let step: TimeInterval = left.2 == "hour" ? .hour : .day
        return (Date(timeIntervalSince1970: max((reset / step).rounded() * step, now.timeIntervalSince1970 + .hour)), nil)
    }

    /// `-$1,234.50` → -1234.5.
    private static func number(_ text: Substring) -> Double? {
        Double(text.filter { $0 != "$" && $0 != "," }).flatMap { $0.isFinite ? $0 : nil }
    }
}
