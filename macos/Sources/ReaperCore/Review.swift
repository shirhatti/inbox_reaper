import Foundation

public enum BatchStatus: String, Codable, Sendable {
    case dryRun = "dry_run"
    case ready, deleting, done, discarded, failed
}

public struct Batch: Codable, Sendable, Identifiable, Equatable {
    public var id: Int
    public var firstUID: Int
    public var lastUID: Int
    public var size = 0
    public var uidvalidity: String?
    public var status = BatchStatus.dryRun
    public var createdAt = Date()
    public var finishedAt: Date?
    public var proposed = 0
    public var marked = 0
    public var deleted = 0
    public var remaining: Int?
    public var inboxAfter: Int?
    public var remainingAfter: Int?
    public var prefetched = false
    public var error: String?
    public var cost: Double?

    enum CodingKeys: String, CodingKey {
        case id, size, uidvalidity, status, proposed, marked, deleted, remaining, prefetched, error, cost
        case firstUID = "first_uid"
        case lastUID = "last_uid"
        case createdAt = "created_at"
        case finishedAt = "finished_at"
        case inboxAfter = "inbox_after"
        case remainingAfter = "remaining_after"
    }

}

public struct ReviewState: Codable, Sendable {
    public var version = 1
    public var email: String
    public var batches: [Batch] = []

    /// The message numbers scanned so far. Each page took everything in its range.
    func ranges(except id: Int) -> [ClosedRange<Int>] {
        batches.filter { $0.id != id && $0.size > 0 && $0.status != .discarded && $0.status != .failed && $0.firstUID <= $0.lastUID }
            .map { $0.firstUID...$0.lastUID }
    }
}

// MARK: risk

public enum Tier: String, CaseIterable, Sendable, Comparable {
    case high = "High"
    case medium = "Medium"
    case low = "Low"
    private var order: Int { Self.allCases.firstIndex(of: self)! }
    public static func < (a: Tier, b: Tier) -> Bool { a.order < b.order }
}

public struct RiskPoint: Sendable, Hashable {
    public var points: Int
    public var why: String
}

/// A report row with what the review screen shows about it.
public struct ReviewItem: Identifiable, Sendable {
    public var row: ReportRow
    /// The page it was scanned in.
    public var page: Int
    public var address: String
    public var name: String
    public var category: String
    public var reason: String
    public var age: TimeInterval
    public var points: [RiskPoint] = []
    /// Says something that stops mattering: shipped, a statement is ready, a calendar reminder.
    public var isNotice = false
    public var id: String { row.uid }
    public var score: Int { points.reduce(0) { $0 + $1.points } }
    public var tier: Tier { score >= 3 ? .high : score >= 1 ? .medium : .low }

    /// Why it might matter, in a few words.
    public var cautions: String {
        points.filter { $0.points > 0 && $0.why != Self.lone }.map(\.why).joined(separator: ", ")
    }
    private static let lone = "only delete from this sender"

    private static let categories: [(String, Rx)] = [
        // Surveys first: one about a credit card is still just a survey
        ("surveys", #"survey|feedback|your opinion|opinion matters|how did we do|how was your|rate (your|us)|tell us (what|how)|review your (recent|experience)"#),
        ("security", #"password|sign[- ]?in|log[- ]?in|verif|security|\bcode\b|2fa|two-factor|authenticat|new device"#),
        ("financial", #"statement|payment|bank|invoice|receipt|\btax|1099|w-?2|deposit|transfer|refund|balance|transaction|autopay|billing|credit|loan"#),
        ("records", #"reservation|itinerary|ticket|booking|appointment|insurance|policy|claim|lease|contract|offer letter|medical|prescription"#),
        ("orders", #"order|shipped|deliver|package|tracking|return"#),
        ("social", #"comment|liked|connection|mention|tagged|follower|notification|invited you|shared"#),
        ("promotions", #"% off|sale\b|deal|free shipping|exclusive|save |discount|coupon|last chance|new arrivals|picks"#),
    ].map { ($0.0, Rx($0.1, ignoreCase: true)) }
    private static let notice = Rx(
        #"^(\S+ )?(shipped|delivered|out for delivery|now arriving|arriving)\b.{0,3}[:0-9]|^delivery (estimate )?update|^your .{0,90}\b(has shipped|shipped!?$|has been (shipped|delivered)|was delivered|is out for delivery|is on (its|the) way|has arrived)|^your .{0,60}statement\b.{0,25} is (now )?(available|ready)|^notification: .* @ "#,
        ignoreCase: true)
    private static let sensitive: Set<String> = ["financial", "security", "records"]
    private static let automated = Rx(
        #"no[-_.]?reply|do[-_.]?not[-_.]?reply|news|notif|alert|info|hello|orders?|marketing|mail(er)?|updates?|bookings?|support|team|digest|promo|account|service"#,
        ignoreCase: true)
    private static let person = Rx(#"[a-z]+[._][a-z]+"#)
    private static let from = Rx(#"^\s*"?([^"<]*?)"?\s*<([^>]+)>\s*$"#)

    /// Mailboxes people have, rather than companies, and public bodies.
    private static let people = Rx(
        #"@((gmail|googlemail|aol|aim|yahoo|ymail|rocketmail|hotmail|outlook|live|msn|icloud|me|mac|comcast|verizon|att|sbcglobal|pacbell|bellsouth|cox|charter|roadrunner|earthlink|juno|netzero|gmx|mail|proton|protonmail|frontier|optonline|centurylink|windstream)\.(com|net|org)|(\w+\.)?rr\.com|(\w+\.)*yahoo\.\S+)$|\.(gov|mil|edu|us)$|\.k12\.|@\w*(usd|uhsd|isd)\.(org|net)$"#,
        ignoreCase: true)
    private static let papers = Rx(
        #"\breceipt|\binvoice|\bpayment|\bpaid\b|statement|\border(s)? (confirm|number|no\b|#|status|id)|(your|about your|the) .{0,30}\border\b|confirmation|registration|account .{0,12}(created|closed|cancell?ed|information)|has been created|\brefund|\breturn label|\bcase\b ?[#:]|\sv\.\s|\bclass action|\blegal notice|\bcontract\b|\bagreement\b|\bwarranty registration|\bappointment|\bprescription|\btest results?|\bmedical record|\btax (form|return|doc)|\b1099\b|\bw-?2\b|\bpolicy (number|document|renew)|\blease\b|thank you for your"#,
        ignoreCase: true)
    private static let passing = Rx(
        #"\bcode\b|passcode|password|\bpin\b|verif|daily digest|confirm .{0,30}(e-?mail|account|subscription)"#, ignoreCase: true)

    /// Worth a look before deleting with thousands of others: it may be from a
    /// person, or a receipt or record. Errs towards yes.
    var deservesALook: Bool {
        let digest = address.hasSuffix("usps.gov") || address.hasSuffix("usps.com")
        if !digest, Self.people.matches(address) { return true }
        if Self.papers.matches(row.subject) { return true }
        return row.reason == "expired" && !Self.passing.matches(row.subject)
    }

    private static let networks = Rx(
        #"[@.](facebook|facebookmail|twitter|linkedin|pinterest|instagram|tumblr|myspace|classmates|tagged|hi5|foursquare|flickr|youtube|quora|meetup|nextdoor|zynga)\.com$|@plus\.google\.com$"#)
    private static let message = Rx(#"\bmessage|\binbox\b|\bwrote\b|\bphoto album"#, ignoreCase: true)

    /// Judged on what it says, and nothing about money, orders, security or
    /// records, nor a message somebody sent through a website.
    var isRoutine: Bool {
        (row.isDelete || ["ai_classified", "combiner", "fast_path"].contains(row.reason))
            && !Self.sensitive.contains(category) && category != "orders" && !Self.message.matches(row.subject)
    }

    /// Whether a sender's emails are notifications or ads throughout: an automatic
    /// address, hardly anything that isn't routine, and either a social network or
    /// mostly social, promotional or already found to be junk. Errs towards no.
    static func isBulk(_ address: String, _ items: [ReviewItem]) -> Bool {
        guard !people.matches(address), automated.matches(address.components(separatedBy: "@")[0]) else { return false }
        guard 10 * items.count(where: { !$0.isRoutine }) <= items.count else { return false }
        if networks.matches(address) { return true }
        let junk = items.count { $0.row.isDelete || ["social", "promotions", "surveys"].contains($0.category) }
        return 2 * junk >= items.count
    }

    static func address(_ sender: String) -> String {
        let a = (from.groups(sender)?[2] ?? sender).stripped.lowercased()
        return a.isEmpty ? "(no sender)" : a
    }

    init(_ row: ReportRow, page: Int, now: Date) {
        self.row = row
        self.page = page
        let m = Self.from.groups(row.sender)
        address = Self.address(row.sender)
        let display = (m?[1] ?? "").stripped
        name = display.isEmpty ? address : display
        category = Self.categories.first { $0.1.matches(row.subject) }?.0 ?? "other"
        // Only what the AI or the trained rules kept: attachments and your own words are hard keeps
        isNotice = !row.isDelete && ["ai_classified", "combiner", "fast_path"].contains(row.reason)
            && Self.notice.matches(row.subject.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        age = max(0, now.timeIntervalSince(row.date))
        reason =
            switch (row.aiModel, row.reason) {
            case (AIModel.local?, _): "AI: this Mac"
            case (let m?, _): "AI: " + (m.contains("opus") ? "Opus" : m.contains("sonnet") ? "Sonnet" : m)
            case (_, "combiner"): "combiner"
            case (_, "fast_path"): "quick check"
            case (_, let r?): r.replacingOccurrences(of: "_", with: " ")
            default: "?"
            }
    }

    /// Items for a report, with risk points for the proposed deletes.
    public static func build(_ rows: [ReportRow], page: Int, now: Date = Date()) -> [ReviewItem] {
        var items = rows.map { ReviewItem($0, page: page, now: now) }
        var perSender: [String: Int] = [:]
        for i in items where i.row.isDelete { perSender[i.address, default: 0] += 1 }
        let year: TimeInterval = 365 * 86400
        for i in items.indices where items[i].row.isDelete {
            let r = items[i]
            var p: [RiskPoint] = []
            let expired = r.row.reason == "expired"
            if expired {
                p.append(RiskPoint(points: -2, why: "expired one-time code"))
            } else if sensitive.contains(r.category) {
                p.append(RiskPoint(points: 2, why: "\(r.category) category"))
            }
            if r.age < year {
                p.append(RiskPoint(points: 2, why: "under a year old"))
            } else if r.age < 3 * year {
                p.append(RiskPoint(points: 1, why: "under 3 years old"))
            } else if r.age >= 5 * year {
                p.append(RiskPoint(points: -1, why: "over 5 years old"))
            }
            if perSender[r.address] == 1, !expired {
                p.append(RiskPoint(points: 1, why: Self.lone))
            }
            let local = r.address.components(separatedBy: "@")[0]
            if !automated.matches(local), person.matches(local) {
                p.append(RiskPoint(points: 1, why: "address looks like a person"))
            }
            items[i].points = p
        }
        return items
    }
}

// MARK: unsubscribe

public struct UnsubscribeSender: Identifiable, Sendable {
    public var sender: String
    public var address: String
    public var count = 0
    public var links = Unsubscribe()
    /// The one-click link of the newest email that has one, and that email.
    var oneClick: (link: String, uid: String, date: Date)?
    /// Likewise the newest link that asks for an email, and the newest web page.
    var mail: (link: String, uid: String, date: Date)?
    var web: (link: String, uid: String, date: Date)?
    public var email: UnsubscribeEmail? { mail.flatMap { UnsubscribeEmail($0.link) } }
    public var page: URL? { web.flatMap { URL(string: $0.link) } }
    public internal(set) var state = UnsubscribeState.manual
    public var canSend: Bool { oneClick != nil }
    public var name: String {
        let n = Addresses.parse(sender).name
        return n.isEmpty ? address : n
    }
    public var id: String { address }

    static func key(_ sender: String) -> String {
        let p = Addresses.parse(sender)
        return [p.address, p.name, sender].first { !$0.isEmpty }!.stripped.lowercased()
    }

    /// Senders with a usable link, most emails first.
    public static func list(_ rows: [ReportRow]) -> [UnsubscribeSender] {
        var out: [String: UnsubscribeSender] = [:]
        for r in rows {
            let key = key(r.sender)
            var s = out[key] ?? UnsubscribeSender(sender: r.sender, address: key)
            s.count += 1
            if let u = r.unsubscribe {
                if u.oneClick, let l = u.https.first(where: { Unsubscribe.kind($0) == "https" }),
                    s.oneClick.map({ $0.date < r.date }) ?? true
                {
                    s.oneClick = (l, r.uid, r.date)
                }
                if let l = u.https.first(where: { Unsubscribe.kind($0) == "https" }), s.web.map({ $0.date < r.date }) ?? true {
                    s.web = (l, r.uid, r.date)
                }
                if let l = u.mailto.first(where: { UnsubscribeEmail($0) != nil }), s.mail.map({ $0.date < r.date }) ?? true {
                    s.mail = (l, r.uid, r.date)
                }
                // Re-checked: rows are files on disk
                for l in u.https where Unsubscribe.kind(l) == "https" && !s.links.https.contains(l) && s.links.https.count < 4 {
                    s.links.https.append(l)
                }
                for l in u.mailto where Unsubscribe.kind(l) == "mailto" && !s.links.mailto.contains(l) && s.links.mailto.count < 4 {
                    s.links.mailto.append(l)
                }
            }
            out[key] = s
        }
        return out.values.filter { !$0.links.https.isEmpty || !$0.links.mailto.isEmpty }
            .sorted { ($1.count, $0.address) < ($0.count, $1.address) }
    }
}

// MARK: training data

public enum Loss: String, Codable, Sendable, CaseIterable {
    case none, annoying, bad
    var weight: Double { self == .bad ? 10 : self == .annoying ? 3 : 1 }
}

public struct Sample: Codable, Sendable, Identifiable {
    public var uid: String
    public var sampledAt: Date
    public var email: Email
    /// How it was chosen; nil is random too. Only random picks look like the
    /// whole mailbox, so only they measure accuracy.
    public var pickedBy: Pick?
    public var id: String { uid }
    public enum Pick: String, Codable, Sendable { case random, cluster }
    enum CodingKeys: String, CodingKey {
        case uid, email
        case sampledAt = "sampled_at"
        case pickedBy = "picked_by"
    }
}

public struct EmailLabel: Codable, Sendable, Equatable {
    public static let categories = [
        "personal", "work", "receipt", "financial", "shipping", "travel", "security", "medical",
        "government", "promo", "newsletter", "notification", "github", "survey", "other",
    ]
    public var uid: String
    public var labeler = "human"
    public var action: Decision
    public var lifetime: Lifetime = .forever
    public var category = "other"
    public var loss: Loss = .none
    public var labeledAt = Date()
    public var note = ""
    enum CodingKeys: String, CodingKey {
        case uid, labeler, action, lifetime, category, loss, note
        case labeledAt = "labeled_at"
    }

    public init(
        uid: String, action: Decision, lifetime: Lifetime, category: String, loss: Loss, note: String
    ) {
        self.uid = uid
        self.action = action
        self.lifetime = lifetime
        self.category = category
        self.loss = loss
        self.note = String(note.prefix(500))
    }

    /// A keep whose useful life was already over when sampled counts as a delete.
    func effective(_ s: Sample) -> Decision {
        if action == .keep, let ttl = lifetime.ttl, Expiry.age(s.email, now: s.sampledAt) > ttl { return .delete }
        return action
    }
}

enum Training {
    static func examples(_ samples: [Sample], _ labels: [String: EmailLabel], _ c: Config, _ rules: RuleSet?)
        -> [TrainingExample]
    {
        samples.compactMap { s in
            guard let l = labels[s.uid] else { return nil }
            let action = l.effective(s)
            return TrainingExample(
                features: Features.extract(s.email, FeatureContext(config: c, rules: rules, now: s.sampledAt)),
                label: action, weight: action == .keep ? l.loss.weight : 1)
        }
    }
}
