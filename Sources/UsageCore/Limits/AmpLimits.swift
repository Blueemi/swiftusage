import Foundation

/// Amp keeps the login and reports the current account's allowances in `amp usage`.
public struct AmpLimits: LimitsSource {
    public let provider = Provider.amp

    public init() {}

    public func fetch() async -> [AccountLimits] {
        let places = [URL.home.appendingPathComponent(".amp/bin/amp").path, URL.home.appendingPathComponent(".local/bin/amp").path,
                      "/opt/homebrew/bin/amp", "/usr/local/bin/amp"]
        guard let path = places.first(where: FileManager.default.isExecutableFile(atPath:)) else { return [] }
        guard let output = await Command.run(URL(fileURLWithPath: path), ["usage"], timeout: 15), output.status == 0 else {
            return [.failed("amp", .amp, "Run `amp usage` in Terminal to check your Amp login.")]
        }
        return [Self.limits(output.text)]
    }

    static func limits(_ text: String) -> AccountLimits {
        let login = text.firstMatch(of: /(?m)^Signed in as (\S+)/).map { String($0.1) }
        let id = login.map { "amp:" + $0.sha256Prefix } ?? "amp"
        var card = AccountLimits(id: id, provider: .amp, account: login)
        for line in text.split(whereSeparator: \.isNewline) {
            if let free = line.firstMatch(of: /^\*\*Amp Free:\*\* ([\d.]+)% remaining/), let left = Double(free.1) {
                card.meters.append(.percent("daily", "Daily free", used: 100 - left, resetsAt: nil, period: nil))
            } else if let tier = line.firstMatch(of: /^\*\*Amp (.+?) Tier:\*\*/) {
                card.plan = String(tier.1)
                if let agent = line.firstMatch(of: /agent usage \$([\d,.]+) of \$([\d,.]+) remaining/),
                   let left = Double(agent.1.filter { $0 != "," }), let total = Double(agent.2.filter { $0 != "," }), total > 0 {
                    card.meters.append(LimitMeter(id: "agent", label: "Agent", used: max(0, total - left), limit: total, unit: .dollars))
                }
                if let orb = line.firstMatch(of: /orb usage ([\d,.]+h) of ([\d,.]+h).*? remaining \(([\d.]+)%\)/), let left = Double(orb.3) {
                    card.meters.append(.percent("orb", "Orb hours", used: 100 - left, resetsAt: nil, period: nil))
                    card.notes.append(LimitNote(id: "hours", label: "Orb hours left", value: "\(orb.1) of \(orb.2)"))
                }
                if let period = line.firstMatch(of: /period \d{4}-\d{2}-\d{2} to (\d{4}-\d{2}-\d{2})/) {
                    card.notes.append(LimitNote(id: "renewal", label: "Period ends", value: String(period.1)))
                }
            } else if let credits = line.firstMatch(of: /^\*\*Individual credits:\*\* (-?\$[\d,.]+) remaining/) {
                card.notes.append(LimitNote(id: "credits", label: "Credits", value: String(credits.1)))
            }
        }
        if card.meters.isEmpty && card.notes.isEmpty {
            return .failed(id, .amp, account: login, "`amp usage` reported no limits SwiftUsage knows.")
        }
        return card
    }
}
