import Foundation

public enum Decision: String, Codable, Sendable { case keep, delete, uncertain }

public enum FilterReason: String, Codable, Sendable {
    case attachment, keyword, whitelist
    case senderPattern = "sender_pattern"
    case rule, expired
    case timeSensitive = "time_sensitive"
    case combiner
    case fastPath = "fast_path"
    case aiClassified = "ai_classified"
    case undecided, none
}

public struct Unsubscribe: Codable, Sendable, Equatable {
    public var https: [String] = []
    public var mailto: [String] = []
    public var oneClick = false

    enum CodingKeys: String, CodingKey {
        case https, mailto
        case oneClick = "one_click"
    }

    static let maxLinks = 4
    private static let bracketed = Rx(#"<([^<>]*)>"#)

    /// "https" or "mailto" for a link worth showing, else nil.
    public static func kind(_ url: String) -> String? {
        guard !url.isEmpty, url.unicodeScalars.count <= 2048,
            !url.unicodeScalars.contains(where: { "<>\"'".unicodeScalars.contains($0) }),
            let colon = url.firstIndex(of: ":")
        else { return nil }
        let rest = url[url.index(after: colon)...]
        switch url[..<colon].lowercased() {
        case "https":
            let host = TextUtils.netloc(url).rpartition("@").1.components(separatedBy: ":")[0]
            return host.isEmpty ? nil : "https"
        case "mailto":
            return rest.split(separator: "?", maxSplits: 1).first?.contains("@") == true ? "mailto" : nil
        default: return nil
        }
    }

    static func parse(_ value: String?, post: String?) -> Unsubscribe? {
        guard let value, !value.isEmpty else { return nil }
        var found = bracketed.allGroups(value).map { $0[1] }
        if found.isEmpty { found = value.components(separatedBy: ",") }
        var out = Unsubscribe()
        for raw in found {
            let url = raw.words.joined()
            switch kind(url) {
            case "https" where !out.https.contains(url) && out.https.count < maxLinks: out.https.append(url)
            case "mailto" where !out.mailto.contains(url) && out.mailto.count < maxLinks:
                out.mailto.append(url)
            default: break
            }
        }
        if out.https.isEmpty, out.mailto.isEmpty { return nil }
        out.oneClick =
            !out.https.isEmpty
            && (post ?? "").words.joined().lowercased().contains("list-unsubscribe=one-click")
        return out
    }
}

public struct Email: Codable, Sendable, Identifiable {
    public var uid: String
    public var subject: String
    public var sender: String
    public var body: String
    public var date: Date
    public var attachments: [String] = []
    /// Every named file in the message, shown inline or attached. Not saved;
    /// scans use `attachments`, as the Python tool does.
    var files: [String] = []
    public var hasListUnsubscribe = false
    public var unsubscribe: Unsubscribe?
    public var headers: [String: String] = [:]
    public var links: [String] = []
    public var imageCount = 0
    public var trackingPixels = 0

    public var id: String { uid }

    enum CodingKeys: String, CodingKey {
        case uid, subject, sender, body, date, attachments, unsubscribe, headers, links
        case hasListUnsubscribe = "has_list_unsubscribe"
        case imageCount = "image_count"
        case trackingPixels = "tracking_pixels"
    }

    public init(uid: String, subject: String, sender: String, body: String, date: Date) {
        self.uid = uid
        self.subject = subject
        self.sender = sender
        self.body = body
        self.date = date
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uid = try c.decode(String.self, forKey: .uid)
        subject = try c.decode(String.self, forKey: .subject)
        sender = try c.decode(String.self, forKey: .sender)
        body = try c.decode(String.self, forKey: .body)
        date = try c.decode(Date.self, forKey: .date)
        attachments = try c.decodeIfPresent([String].self, forKey: .attachments) ?? []
        hasListUnsubscribe = try c.decodeIfPresent(Bool.self, forKey: .hasListUnsubscribe) ?? false
        unsubscribe = try c.decodeIfPresent(Unsubscribe.self, forKey: .unsubscribe)
        headers = try c.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        links = try c.decodeIfPresent([String].self, forKey: .links) ?? []
        imageCount = try c.decodeIfPresent(Int.self, forKey: .imageCount) ?? 0
        trackingPixels = try c.decodeIfPresent(Int.self, forKey: .trackingPixels) ?? 0
    }
}

public struct EmailDecision: Sendable {
    public var decision: Decision
    public var reason: FilterReason
    public var confidence: Double = 1
    public var aiModel: String?
}

// MARK: parsing a raw message

extension Email {
    static let maxBody = 4000
    static let maxHeader = 2000
    static let keptHeaders: Set<String> = [
        "list-id", "list-unsubscribe", "list-unsubscribe-post", "precedence", "auto-submitted",
        "feedback-id", "in-reply-to", "references", "reply-to", "to", "cc", "return-path",
        "authentication-results", "dkim-signature", "x-mailer", "x-github-reason",
        "x-microsoft-antispam", "x-ms-exchange-organization-scl", "x-sg-eid", "x-mailgun-tag",
        "x-mailgun-sid", "x-mc-user", "x-campaign", "x-campaignid", "x-sfmc-stack",
        "x-ses-outgoing", "x-mandrill-user", "x-msys-api", "x-cm-message-id",
        "x-marketo-message-id", "x-mailjet-campaign", "x-rpcampaign", "x-emarsys-identify",
        "x-ibm-mkt", "x-job",
    ]

    /// `arrived` is when the mail server got it, for when its own date can't be
    /// read or can't be true.
    public init(uid: String, raw: Data, arrived: Date? = nil) {
        let msg = MIMEMessage.parse(raw)
        let walk = msg.walk

        func part(_ type: String) -> String {
            walk.first { $0.contentType == type && !$0.isAttachment }?.text ?? ""
        }
        func joined(_ name: String) -> String? {
            let values = msg.headers.filter { $0.name.lowercased() == name }
                .map { MIMEMessage.decodeWords(MIMEMessage.text($0.value)) }
            let s = values.joined(separator: ",")
            return s.isEmpty ? nil : s
        }

        var body = ""
        if msg.parts != nil {
            outer: for type in ["text/plain", "text/html"] {
                for p in walk where p.contentType == type && !p.isAttachment {
                    let text = TextUtils.stripMIMEPreamble(p.text)
                    if !text.stripped.isEmpty {
                        body = text
                        break outer
                    }
                }
            }
        } else {
            body = TextUtils.stripMIMEPreamble(msg.text)
        }

        self.init(
            uid: uid, subject: msg.decoded("Subject"), sender: msg.decoded("From"),
            body: TextUtils.truncateSymmetric(body, max: Self.maxBody),
            date: MailDate.sent(msg.decoded("Date"), arrived: arrived))

        let structure = HTMLScanner.structure(part("text/html"))
        links = structure.links.isEmpty ? TextUtils.findURLs(part("text/plain")) : structure.links
        imageCount = structure.images
        trackingPixels = structure.trackingPixels
        hasListUnsubscribe = msg.raw("List-Unsubscribe") != nil
        unsubscribe = Unsubscribe.parse(joined("list-unsubscribe"), post: joined("list-unsubscribe-post"))
        var kept: [String: [String]] = [:]
        for h in msg.headers where Self.keptHeaders.contains(h.name.lowercased()) {
            kept[h.name.lowercased(), default: []].append(MIMEMessage.decodeWords(MIMEMessage.text(h.value)))
        }
        headers = kept.mapValues { string($0.joined(separator: "\n").unicodeScalars.prefix(Self.maxHeader)) }
        files = walk.compactMap(\.filename).filter { !$0.isEmpty }.map(MIMEMessage.decodeWords)
        if msg.parts != nil {
            attachments = walk.filter(\.isAttachment).compactMap(\.filename).filter { !$0.isEmpty }
                .map(MIMEMessage.decodeWords)
        }
    }
}

/// RFC 5322 dates, as tolerant as Python's `parsedate_to_datetime`.
enum MailDate {
    private static let months = [
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
        "january", "february", "march", "april", "may", "june", "july", "august", "september",
        "october", "november", "december",
    ]
    private static let days: Set<String> = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
    private static let zones = [
        "UT": 0, "UTC": 0, "GMT": 0, "Z": 0, "AST": -400, "ADT": -300, "EST": -500, "EDT": -400,
        "CST": -600, "CDT": -500, "MST": -700, "MDT": -600, "PST": -800, "PDT": -700,
    ]

    /// Clocks can be a little off, but nothing is sent long after it arrived.
    static func isTooLate(_ sent: Date, arrived: Date) -> Bool { sent > arrived + 86400 }

    static func sent(_ header: String, arrived: Date?) -> Date {
        let sent = parse(header)
        if let arrived { return sent.flatMap { isTooLate($0, arrived: arrived) ? nil : $0 } ?? arrived }
        return sent ?? Date()
    }

    static func parse(_ header: String) -> Date? {
        var d = header.words
        guard !d.isEmpty else { return nil }
        if d[0].hasSuffix(",") || days.contains(d[0].lowercased()) {
            d.removeFirst()
        } else if let i = d[0].lastIndex(of: ",") {
            d[0] = String(d[0][d[0].index(after: i)...])
        }
        if d.count == 3 {
            let bits = d[0].components(separatedBy: "-")
            if bits.count == 3 { d = bits + d[1...] }
        }
        if d.count == 4 {
            let s = d[3]
            if let i = s.firstIndex(of: "+") ?? s.firstIndex(of: "-"), i > s.startIndex {
                d[3...] = [String(s[..<i]), String(s[i...])]
            } else {
                d.append("")
            }
        }
        guard d.count >= 5 else { return nil }
        var (dd, mm, yy, tm, tz) = (d[0], d[1].lowercased(), d[2], d[3], d[4])
        guard !dd.isEmpty, !mm.isEmpty, !yy.isEmpty else { return nil }
        if !months.contains(mm) {
            (dd, mm) = (mm, dd.lowercased())
            guard months.contains(mm) else { return nil }
        }
        let month = months.firstIndex(of: mm)! % 12 + 1
        if dd.hasSuffix(",") { dd.removeLast() }
        if let i = yy.firstIndex(of: ":"), i > yy.startIndex { (yy, tm) = (tm, yy) }
        if yy.hasSuffix(",") { yy.removeLast() }
        guard let y0 = yy.first else { return nil }
        if !y0.isNumber { (yy, tz) = (tz, yy) }
        if tm.hasSuffix(",") { tm.removeLast() }
        var t = tm.components(separatedBy: ":")
        if t.count == 1, tm.contains(".") { t = tm.components(separatedBy: ".") }
        if t.count == 2 { t.append("0") }
        guard t.count == 3, var year = Int(yy), let day = Int(dd), let h = Int(t[0]), let m = Int(t[1]),
            let s = Int(t[2])
        else { return nil }
        if year < 100 { year += year > 68 ? 1900 : 2000 }
        let zone = zones[tz.uppercased()] ?? Int(tz) ?? 0
        let offset = (zone < 0 ? -1 : 1) * ((abs(zone) / 100) * 3600 + (abs(zone) % 100) * 60)
        var c = DateComponents(year: year, month: month, day: day, hour: h, minute: m, second: s)
        c.timeZone = TimeZone(secondsFromGMT: 0)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = c.timeZone!
        guard (0..<24).contains(h), (0..<60).contains(m), (0..<60).contains(s), abs(offset) < 86400,
            let date = cal.date(from: c), cal.component(.day, from: date) == day,
            cal.component(.month, from: date) == month
        else { return nil }
        return date.addingTimeInterval(Double(-offset))
    }
}

// MARK: JSON shared with the Python tool

/// ISO 8601 timestamps with microseconds, readable by both tools.
public enum Stamp {
    private static let pattern = Rx(
        #"^(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d)(?::(\d\d)(?:\.(\d{1,9}))?)?\s*(Z|[+-]\d\d:?\d\d(?::\d\d)?)?$"#)

    public static func parse(_ s: String) -> Date? {
        guard let g = pattern.groups(s) else { return nil }
        var c = DateComponents(
            year: Int(g[1]), month: Int(g[2]), day: Int(g[3]), hour: Int(g[4]), minute: Int(g[5]),
            second: Int(g[6]) ?? 0)
        if g[8].isEmpty {
            c.timeZone = .current  // older files hold naive local times
        } else if g[8] == "Z" {
            c.timeZone = TimeZone(secondsFromGMT: 0)
        } else {
            let digits = g[8].dropFirst().filter(\.isNumber)
            let secs = Int(digits.prefix(2))! * 3600 + Int(digits.dropFirst(2).prefix(2))! * 60
            c.timeZone = TimeZone(secondsFromGMT: g[8].hasPrefix("-") ? -secs : secs)
        }
        let fraction = g[7].isEmpty ? 0 : Double("0." + g[7])!
        return Calendar(identifier: .gregorian).date(from: c)?.addingTimeInterval(fraction)
    }

    public static func format(_ date: Date, zone: String = "Z") -> String {
        let micros = Int64((date.timeIntervalSince1970 * 1_000_000).rounded())
        let secs = Int(floor(Double(micros) / 1_000_000))
        let frac = Int(micros - Int64(secs) * 1_000_000)
        var t = time_t(secs)
        var parts = tm()
        gmtime_r(&t, &parts)
        let base = String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d", parts.tm_year + 1900, parts.tm_mon + 1,
            parts.tm_mday, parts.tm_hour, parts.tm_min, parts.tm_sec)
        return base + (frac == 0 ? "" : String(format: ".%06d", frac)) + zone
    }
}

public enum JSON {
    public static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let s = try decoder.singleValueContainer().decode(String.self)
            guard let date = Stamp.parse(s) else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "not a timestamp: \(s)"))
            }
            return date
        }
        return d
    }

    public static func encoder(pretty: Bool = false) -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = pretty ? [.prettyPrinted, .withoutEscapingSlashes] : [.withoutEscapingSlashes]
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(Stamp.format(date))
        }
        return e
    }

    /// Every readable line of a JSON Lines file; a half-written line is skipped.
    public static func lines<T: Decodable>(_ type: T.Type, at url: URL) -> [T] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let d = decoder
        return data.split(separator: 0x0A).compactMap { try? d.decode(T.self, from: Data($0)) }
    }

    public static func append<T: Encodable>(_ value: T, to url: URL) throws {
        var line = try encoder().encode(value)
        line.append(0x0A)
        try append(line, to: url)
    }

    static func append(_ data: Data, to url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.seekToEnd()
        try h.write(contentsOf: data)
    }

    /// `json.dumps(s, ensure_ascii=False)`
    static func pythonString(_ s: String) -> String {
        var out = "\""
        for c in s.unicodeScalars {
            switch c {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case _ where c.value < 0x20: out += String(format: "\\u%04x", c.value)
            default: out.unicodeScalars.append(c)
            }
        }
        return out + "\""
    }
}
