import Foundation

/// Deterministic checks: some decide on their own, all feed the combiner.
enum Filters {
    static func senderDomain(_ sender: String) -> String {
        let parsed = Addresses.parse(sender).address
        return (parsed.isEmpty ? sender : parsed).rpartition("@").1.stripping(" <>").lowercased()
    }

    static func attachments(_ e: Email, _ c: Config) -> EmailDecision? {
        let hit = e.attachments.contains { a in
            c.importantExtensions.contains { a.lowercased().hasSuffix($0.lowercased()) }
        }
        return hit ? EmailDecision(decision: .keep, reason: .attachment) : nil
    }

    static func keywords(_ e: Email, _ c: Config) -> EmailDecision? {
        guard !c.keywords.isEmpty else { return nil }
        let text = "\(e.subject) \(e.body)".lowercased()
        return c.keywords.contains { !$0.isEmpty && text.containsLiteral($0.lowercased()) }
            ? EmailDecision(decision: .keep, reason: .keyword) : nil
    }

    static func whitelist(_ e: Email, _ c: Config) -> EmailDecision? {
        guard !c.whitelist.isEmpty, e.sender.contains("@") else { return nil }
        let domain = senderDomain(e.sender)
        let hit = c.whitelist.map { $0.lowercased() }
            .contains { !$0.isEmpty && (domain == $0 || domain.hasSuffix("." + $0)) }
        return hit ? EmailDecision(decision: .keep, reason: .whitelist) : nil
    }

    private static let orderNumber = Rx(#"(receipt|invoice|order|confirmation)\s*#?\s*\d+"#)
    private static let amazon = [
        "ship-confirm@amazon.com", "auto-confirm@amazon.com", "digital-noreply@amazon.com",
        "order-update@amazon.com",
    ]
    private static let payment = [
        "thank you for your payment", "payment received", "payment confirmation",
        "your package is arriving", "has shipped", "order confirmed", "out for delivery",
        "delivered to",
    ]
    private static let personal = ["@gmail.com", "@outlook.com", "@hotmail.com", "@yahoo.com"]

    static func transactional(_ e: Email, _ c: Config) -> EmailDecision? {
        let sender = e.sender.lowercased()
        if orderNumber.matches(e.subject.lowercased()) {
            return EmailDecision(decision: .keep, reason: .keyword, confidence: 0.98)
        }
        if amazon.contains(where: sender.containsLiteral) {
            return EmailDecision(decision: .keep, reason: .whitelist, confidence: 0.95)
        }
        let text = "\(e.subject) \(e.body)".lowercased()
        if payment.contains(where: text.containsLiteral) {
            return EmailDecision(decision: .keep, reason: .keyword, confidence: 0.9)
        }
        if personal.contains(where: sender.containsLiteral), !sender.containsLiteral("noreply"),
            !sender.containsLiteral("no-reply")
        {
            return EmailDecision(decision: .keep, reason: .whitelist, confidence: 0.85)
        }
        return nil
    }

    private static let atDomain = Rx(#"@([^\s>]+)"#)

    /// Only a signal for the combiner: bank alerts carry these markers too.
    static func looksLikeMarketing(_ e: Email) -> Bool {
        let body = e.body.lowercased()
        var score = 0
        if body.containsLiteral("unsubscribe") { score += 3 }
        if (body.containsLiteral("view") && body.containsLiteral("browser"))
            || (body.containsLiteral("click here") && body.containsLiteral("web browser"))
        {
            score += 2
        }
        if let domain = atDomain.groups(e.sender.lowercased())?[1] {
            if ["e.", "email.", "click.", "view.", "news.", "marketing."].contains(where: domain.hasPrefix) {
                score += 2
            }
            if ["sendgrid", "mailgun", "mailchimp", "constantcontact", "exacttarget"]
                .contains(where: domain.containsLiteral)
            {
                score += 2
            }
        }
        if e.hasListUnsubscribe || body.containsLiteral("list-unsubscribe") || body.containsLiteral("list-id") {
            score += 2
        }
        return score >= 3
    }

    /// Hard keeps, expiry, rules, then (without a combiner) heuristics.
    static func deterministic(
        _ e: Email, _ c: Config, rules: RuleSet?, heuristics: Bool, now: Date = Date()
    ) -> EmailDecision? {
        if let d = attachments(e, c) ?? keywords(e, c) ?? whitelist(e, c) { return d }
        if let d = Expiry.check(e, now: now) { return d }
        if let d = rules?.decide(e) { return d }
        return heuristics ? transactional(e, c) : nil
    }
}

public enum Lifetime: String, Codable, Sendable, CaseIterable {
    case minutes, days, forever

    var ttl: TimeInterval? {
        switch self {
        case .minutes: 3600
        case .days: 30 * 86400
        case .forever: nil
        }
    }
}

enum Expiry {
    static let fresh: TimeInterval = 1800

    private static let minutes = [
        #"\b(verification|security|one[- ]time|login|log[- ]in|sign[- ]in|access|authentication|auth|2fa|mfa|otp|single[- ]use)\s+(code|passcode|pin|password)\b"#,
        #"\bone[- ]time (password|passcode)\b"#,
        #"\byour code is\b|\bcode:\s*\d{4,8}\b|\b\d{4,8} is your\b"#,
        #"\b(magic|sign[- ]in|log[- ]?in) link\b"#,
        #"\b(verify|confirm) your (e-?mail|email address|account)\b"#,
        #"\breset your password\b|\bpassword reset (request|link|code)\b"#,
        #"\bgate (change|update|is now)\b"#,
        #"\bbattery (level )?is low\b|\blow battery\b"#,
        #"\binformed delivery\b|\bdaily digest\b"#,
    ].map { Rx($0, ignoreCase: true) }

    private static let days = [
        #"\bnew (sign[- ]?in|login|log[- ]in)\b|\bsigned in (to|from|on)\b|\bnoticed a new\b"#,
        #"\bout for delivery\b|\barriving (today|tomorrow)\b|\bhas (been )?delivered\b|\bwas delivered\b|\bdelivery attempt\b"#,
        #"\b(has|have) shipped\b|\bin transit\b|\bon (its|the) way\b|\btracking number\b"#,
        #"\b(reservation|appointment|booking) (is )?(confirmed|confirmation|reminder)\b"#,
        #"\bitinerary\b|\bcheck[- ]in (is )?(now )?open\b|\bboarding pass\b"#,
    ].map { Rx($0, ignoreCase: true) }

    static func lifetime(_ e: Email) -> Lifetime {
        let text = e.subject + "\n" + string(e.body.unicodeScalars.prefix(600))
        if minutes.contains(where: { $0.matches(text) }) { return .minutes }
        return days.contains { $0.matches(text) } ? .days : .forever
    }

    /// Proof that something about an account changed: a record, though its text
    /// often mentions a code.
    private static let changed = Rx(
        #"\bchange[- ]of[- ]address\b|\b(password|user ?name|user ?id|address|phone|e-?mail)\b.*\b(changed|updated|has been reset)\b"#,
        ignoreCase: true)

    static func age(_ e: Email, now: Date) -> TimeInterval { max(0, now.timeIntervalSince(e.date)) }

    /// Keep fresh one-time codes and sign-in links; delete them after an hour.
    static func check(_ e: Email, now: Date) -> EmailDecision? {
        guard lifetime(e) == .minutes, !changed.matches(e.subject) else { return nil }
        let a = age(e, now: now)
        if a <= fresh { return EmailDecision(decision: .keep, reason: .timeSensitive, confidence: 0.9) }
        return a > 3600 ? EmailDecision(decision: .delete, reason: .expired, confidence: 0.9) : nil
    }
}

/// Sender and domain rules written by the command-line tool's `learn`.
public struct RuleSet: Codable, Sendable {
    public struct Rule: Codable, Sendable {
        public var match: String
        public var value: String
        public var action: Decision
        public var agreement: Double?
    }
    public var version = 1
    public var rules: [Rule] = []

    static func load(_ url: URL) throws -> RuleSet? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let set = try JSON.decoder.decode(RuleSet.self, from: Data(contentsOf: url))
        guard set.version == 1 else { throw ReaperError("unsupported rules file version \(set.version)") }
        return set
    }

    func match(_ e: Email) -> Rule? {
        let parsed = Addresses.parse(e.sender).address
        let address = (parsed.isEmpty ? e.sender : parsed).stripping(" <>").lowercased()
        if let r = rules.last(where: { $0.match == "sender" && $0.value.lowercased() == address }) { return r }
        let labels = address.rpartition("@").1.components(separatedBy: ".")
        for i in 0..<max(0, labels.count - 1) {
            let d = labels[i...].joined(separator: ".")
            if let r = rules.last(where: { $0.match == "domain" && $0.value.lowercased() == d }) { return r }
        }
        return nil
    }

    func decide(_ e: Email) -> EmailDecision? {
        match(e).map { EmailDecision(decision: $0.action, reason: .rule, confidence: $0.agreement ?? 1) }
    }
}

public struct ReaperError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
