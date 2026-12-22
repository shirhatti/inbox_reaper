import Foundation

public typealias FeatureVector = [String: Double]

struct FeatureContext {
    var config: Config
    var rules: RuleSet?
    var now = Date()
}

/// Named numeric signals for the combiner, identical to the Python pipeline's.
enum Features {
    static func extract(_ e: Email, _ ctx: FeatureContext) -> FeatureVector {
        var out: FeatureVector = [:]
        for (prefix, values) in [
            ("filter", filter(e, ctx)), ("header", header(e)), ("link", link(e)), ("sender", sender(e)),
            ("content", content(e, ctx)), ("rule", rule(e, ctx)), ("time", time(e, ctx)),
            // Mailbox history isn't gathered by the app; "0" is what combiners trained without it saw
            ("history", ["available": 0]),
        ] {
            for (k, v) in values { out["\(prefix).\(k)"] = v }
        }
        return out
    }

    private static func flag(_ b: Bool) -> Double { b ? 1 : 0 }
    private static func org(_ d: String) -> String {
        d.components(separatedBy: ".").suffix(2).joined(separator: ".")
    }

    private static func filter(_ e: Email, _ ctx: FeatureContext) -> FeatureVector {
        var out: FeatureVector = [:]
        let c = ctx.config
        for (name, keep) in [
            ("attachment", Filters.attachments(e, c)), ("keyword", Filters.keywords(e, c)),
            ("whitelist", Filters.whitelist(e, c)), ("transactional", Filters.transactional(e, c)),
        ] {
            out["\(name)_keep"] = flag(keep != nil)
            out["\(name)_delete"] = 0
        }
        out["marketing_keep"] = 0
        out["marketing_delete"] = flag(Filters.looksLikeMarketing(e))
        return out
    }

    // MARK: headers

    private static let espHeaders = [
        "x-sg-eid", "x-mailgun-tag", "x-mailgun-sid", "x-mc-user", "x-campaign", "x-campaignid",
        "x-sfmc-stack", "x-ses-outgoing", "x-mandrill-user", "x-msys-api", "x-cm-message-id",
        "x-marketo-message-id", "x-mailjet-campaign", "x-rpcampaign", "x-emarsys-identify",
        "x-ibm-mkt", "x-job",
    ]
    private static let dkimDomain = Rx(#"\bd=([^;\s]+)"#)
    private static let bcl = Rx(#"\bBCL:(\d)"#)
    private static let replyPrefix = Rx(#"\s*(re|fw|fwd|aw|sv)\s*:"#, ignoreCase: true)

    private static func header(_ e: Email) -> FeatureVector {
        let h = e.headers
        func get(_ k: String) -> String { h[k] ?? "" }
        let from = Filters.senderDomain(e.sender)
        let auth = get("authentication-results").lowercased()
        let dkim = dkimDomain.allGroups(get("dkim-signature")).map { $0[1].lowercased() }
        let level = bcl.groups(get("x-microsoft-antispam")).flatMap { Double($0[1]) }
        let scl = get("x-ms-exchange-organization-scl").stripped
        let replyTo = Addresses.parse(get("reply-to")).address.rpartition("@").1.lowercased()
        let recipients = Addresses.parseAll([get("to"), get("cc")]).filter { !$0.address.isEmpty }
        let github = get("x-github-reason").stripped.lowercased()
        return [
            "list_id": flag(h["list-id"] != nil),
            "list_unsubscribe": flag(e.hasListUnsubscribe || h["list-unsubscribe"] != nil),
            "one_click_unsubscribe": flag(h["list-unsubscribe-post"] != nil),
            "precedence_bulk": flag(["bulk", "list", "junk"].contains(get("precedence").stripped.lowercased())),
            "auto_submitted": flag(!["", "no"].contains(get("auto-submitted").stripped.lowercased())),
            "feedback_id": flag(h["feedback-id"] != nil),
            "esp": flag(espHeaders.contains { h[$0] != nil }),
            "reply_thread": flag(h["in-reply-to"] != nil),
            "subject_reply": flag(replyPrefix.matchesPrefix(e.subject)),
            "dkim": flag(!dkim.isEmpty),
            "dkim_aligned": flag(dkim.contains { org($0) == org(from) }),
            "spf_pass": flag(auth.containsLiteral("spf=pass")),
            "dmarc_pass": flag(auth.containsLiteral("dmarc=pass")),
            "reply_to_elsewhere": flag(!replyTo.isEmpty && org(replyTo) != org(from)),
            "many_recipients": flag(recipients.count > 3),
            "bulk_complaint_level": (level ?? 0) / 9,
            "spam_confidence": !scl.isEmpty && scl.allSatisfy(\.isNumber) ? (Double(scl) ?? 0) / 9 : 0,
            "github": flag(h["x-github-reason"] != nil),
            "github_direct": flag(
                ["mention", "review_requested", "assign", "author", "team_mention"].contains(github)),
        ]
    }

    // MARK: links

    private static let tracking = Rx(
        #"(^|\.)(click|clicks|email|e|em|links?|trk|track|t|r|go|mail)\.|list-manage|sendgrid\.net|mailchi\.mp|exacttarget|awstrack|/track|/click|/ls/click|utm_(source|medium|campaign)"#,
        ignoreCase: true)

    private static func link(_ e: Email) -> FeatureVector {
        let from = org(Filters.senderDomain(e.sender))
        let n = Double(e.links.count)
        let tracked = Double(e.links.filter(tracking.matches).count)
        let offsite = Double(e.links.filter { org(TextUtils.urlDomain($0)) != from }.count)
        return [
            "count": min(n, 50) / 50,
            "tracking_share": n > 0 ? tracked / n : 0,
            "offsite_share": n > 0 ? offsite / n : 0,
            "images": Double(min(e.imageCount, 30)) / 30,
            "tracking_pixel": flag(e.trackingPixels > 0),
        ]
    }

    // MARK: sender

    private static let freemail: Set<String> = [
        "gmail.com", "googlemail.com", "yahoo.com", "outlook.com", "hotmail.com", "live.com",
        "msn.com", "icloud.com", "me.com", "aol.com", "proton.me", "protonmail.com",
    ]
    private static let automated = Rx(
        #"no-?reply|do-?not-?reply|notifications?|notify|alerts?|news(letter)?|mailer|info|updates?|digest|marketing|offers?|deals|promo|hello|team"#,
        ignoreCase: true)
    private static let personName = Rx(#"[A-Z][a-z]+(?:[-'][A-Z]?[a-z]+)?"#)
    private static let via = Rx(#"\bvia\b"#, ignoreCase: true)

    private static func isPerson(_ name: String, _ local: String) -> Bool {
        let words = name.replacingLiteral("\"", with: "").words
        guard (2...3).contains(words.count), words.allSatisfy(personName.matchesWhole) else { return false }
        let letters = local.filter { ("a"..."z").contains($0) }
        return words.contains { $0.count >= 3 && letters.contains($0.lowercased()) }
    }

    private static func sender(_ e: Email) -> FeatureVector {
        let (name, address) = Addresses.parse(e.sender)
        let (local, domain) = address.lowercased().rpartition("@")
        return [
            "freemail": flag(freemail.contains(domain)),
            "automated_local_part": flag(automated.matches(local)),
            "subdomain_sender": flag(domain.filter { $0 == "." }.count >= 2),
            "has_display_name": flag(!name.stripped.isEmpty),
            "person": flag(isPerson(name, local)),
            "via_service": flag(via.matches(name)),
        ]
    }

    // MARK: content

    private static let recordSubject = Rx(
        #"\b(receipts?|statements?|invoices?|orders?|reservations?|bookings?|itinerar(y|ies)|redemptions?|applications?|tax|1099|w-?2|polic(y|ies)|claims?|refunds?|payments?|bills?|deposits?|withdrawals?|transfers?|confirm(ed|ation)|cancel(l)?ed|contracts?|lease|documents?|tickets? (for|to)|e-?tickets?)\b"#,
        ignoreCase: true)
    private static let recordBody = Rx(
        #"\b(order (number|total|summary|date)|total (charged|paid|amount)|amount (due|paid|charged)|subtotal|account (number|ending)|transaction (id|date|details)|payment method|billing address|confirmation (number|code)|reservation (number|code)|(available|ready) to view|view your statement)\b"#,
        ignoreCase: true)
    private static let promo = Rx(
        #"\d+\s?% off|\bsale\b|\bdeals?\b|\bsave( up to)?\b|limited[- ]time|last chance|ends (today|tonight|soon|sunday|midnight)|free shipping|\bexclusive\b|new arrivals|don'?t miss|\bshop (now|the)\b|\b(special )?offers?\b|\bcoupons?\b|promo code|\bfree\b|best[- ]sellers?|\bjust dropped\b|\bhurry\b|\btreat yourself\b"#,
        ignoreCase: true)
    private static let price = Rx(#"[$£€₹]\s?\d|\d+\s?%"#)
    private static let amount = Rx(#"[$£€₹]\s?\d[\d,]*\.\d{2}\b|\b(USD|INR|EUR)\s?\d"#)
    private static let identifier = Rx(
        #"\b(order|confirmation|reservation|booking|invoice|receipt|record locator)\s*(#|no\.?|number|code|id)?\s*[:#]?\s*(?=[A-Z0-9-]*\d)[A-Z0-9-]{5,}\b"#,
        ignoreCase: true)
    private static let accountEnding = Rx(#"\bend(ing|s) in:?\s*\d{4}\b|[*xX•]{2,}\s?\d{4}\b"#, ignoreCase: true)
    private static let genericGreeting = Rx(
        #"\b(dear|hi|hello)\s+(valued\s+)?(customer|member|client|guest|subscriber|shopper|traveler|user|cardmember)\b"#,
        ignoreCase: true)
    private static let shared = Rx(#"\bshared\b.*\bwith you\b|\binvited you\b"#, ignoreCase: true)
    private static let emoji = Rx("[\\U0001f000-\\U0001faff\\u2600-\\u27bf\\u2b00-\\u2bff]")
    private static let caps = Rx(#"\b[A-Z]{3,}\b"#)
    // Spelled out: ICU's \w also matches marks and joiners, Python's doesn't
    private static let word = Rx(#"[\p{L}\p{N}_]+"#)
    private static let nameWord = Rx(#"\p{L}+"#)
    private static let localWord = Rx(#"[a-z]+"#)

    static func ownerNames(_ e: Email, _ c: Config) -> [String] {
        let me = c.email.lowercased()
        for (name, address) in Addresses.parseAll([e.headers["to"] ?? "", e.headers["cc"] ?? ""])
        where !me.isEmpty && address.lowercased() == me && !name.isEmpty {
            return nameWord.all(name).filter { $0.unicodeScalars.count >= 3 }
        }
        return localWord.all(me.components(separatedBy: "@")[0]).filter { $0.count >= 4 }
    }

    private static func content(_ e: Email, _ ctx: FeatureContext) -> FeatureVector {
        let me = ctx.config.email.lowercased()
        let names = ownerNames(e, ctx.config)
        let nameRx =
            names.isEmpty
            ? nil
            : Rx(
                #"\b("# + names.map(NSRegularExpression.escapedPattern).joined(separator: "|") + #")\b"#,
                ignoreCase: true)
        let opening = string(e.body.unicodeScalars.prefix(300))
        let words = Double(word.count(e.body))
        let both = e.subject + "\n" + e.body
        return [
            "record_subject": flag(recordSubject.matches(e.subject)),
            "record_body": Double(min(recordBody.count(e.body), 3)) / 3,
            "promo_subject": flag(promo.matches(e.subject)),
            "promo_body": Double(min(promo.count(e.body), 5)) / 5,
            "price_subject": flag(price.matches(e.subject)),
            "emoji_subject": flag(emoji.matches(e.subject)),
            "caps_subject": flag(caps.count(e.subject) >= 2),
            "exclaim_subject": flag(e.subject.contains("!")),
            "identifier": flag(identifier.matches(both)),
            "account_ending": flag(accountEnding.matches(both)),
            "amount": flag(amount.matches(both)),
            "addressed_to_me": flag(
                !me.isEmpty
                    && Addresses.parseAll([e.headers["to"] ?? ""]).contains { $0.address.lowercased() == me }),
            "name_subject": flag(nameRx?.matches(e.subject) ?? false),
            "name_greeting": flag(nameRx?.matches(opening) ?? false),
            "generic_greeting": flag(genericGreeting.matches(opening)),
            "shared_with_you": flag(shared.matches(e.subject)),
            "words": log1p(words) / log1p(5000),
            "link_density": min(Double(e.links.count) / max(words, 1) * 100, 10) / 10,
            "image_density": min(Double(e.imageCount) / max(words, 1) * 100, 10) / 10,
        ]
    }

    // MARK: rules, time

    private static func rule(_ e: Email, _ ctx: FeatureContext) -> FeatureVector {
        let r = ctx.rules?.match(e)
        return ["keep": flag(r?.action == .keep), "delete": flag(r?.action == .delete)]
    }

    private static func time(_ e: Email, _ ctx: FeatureContext) -> FeatureVector {
        let life = Expiry.lifetime(e)
        let age = Expiry.age(e, now: ctx.now)
        return [
            "lifetime_minutes": flag(life == .minutes),
            "lifetime_days": flag(life == .days),
            "expired": flag(life.ttl.map { age > $0 } ?? false),
            "fresh": flag(life == .minutes && age <= Expiry.fresh),
            "log_age_days": log1p(age / 86400) / log1p(3650),
        ]
    }

    // MARK: summary for the AI prompt

    private static let descriptions: [(String, String)] = [
        ("time.expired", "time-sensitive and past its useful life"),
        ("time.fresh", "time-sensitive and still fresh"),
        ("rule.keep", "a learned rule keeps this sender"),
        ("rule.delete", "a learned rule deletes this sender"),
        ("header.precedence_bulk", "sent as bulk mail (Precedence header)"),
        ("header.list_id", "sent to a mailing list (List-Id)"),
        ("header.list_unsubscribe", "has an unsubscribe header"),
        ("header.esp", "sent through a bulk email platform"),
        ("header.github", "GitHub notification"),
        ("header.reply_thread", "a reply in a conversation"),
        ("header.dkim_aligned", "signed by the sender's own domain"),
        ("sender.freemail", "sent from a personal email provider"),
        ("sender.automated_local_part", "automated sender address"),
        ("filter.transactional_keep", "looks transactional (order, payment or receipt)"),
        ("content.record_subject", "subject names a record (receipt, statement, order...)"),
        ("content.identifier", "carries an order, booking or reference number"),
        ("content.account_ending", "mentions an account or card ending"),
        ("content.name_subject", "addresses you by name in the subject"),
        ("content.name_greeting", "greets you by name"),
        ("content.promo_subject", "promotional subject (sale, % off, offer...)"),
        ("content.generic_greeting", "generic greeting (dear customer...)"),
        ("sender.person", "written by a person, not a brand"),
        ("sender.via_service", "shared by a person through a service"),
        ("link.tracking_pixel", "contains a tracking pixel"),
    ]

    static func describe(_ f: FeatureVector) -> String {
        var fired = descriptions.filter { (f[$0.0] ?? 0) >= 0.5 }.map(\.1)
        if (f["link.tracking_share"] ?? 0) >= 0.5 { fired.append("most links are tracking links") }
        return fired.prefix(8).joined(separator: "; ")
    }
}
