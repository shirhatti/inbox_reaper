import Foundation

/// A line of `unsubscribed.jsonl`; the last one for an address counts.
struct UnsubscribeResult: Codable, Sendable {
    static let confirmed = "confirmed on the web page"
    static let emailed = "emailed"
    static let notSent = "email not sent: "
    var address: String
    var name: String
    var host: String
    /// The email the link came from.
    var uid: String
    /// The status code the sender's website answered with, or what went wrong.
    var result: String
    var at = Date()

    var succeeded: Bool { result == Self.confirmed || result == Self.emailed || (result.count == 3 && result.hasPrefix("2")) }

    var problem: String {
        switch result {
        case let r where r.hasPrefix(Self.notSent): "Couldn't send the email. " + r.dropFirst(Self.notSent.count)
        case "404", "410": "The unsubscribe link no longer works"
        case let r where r.count == 3 && r.hasPrefix("3"): "Their website didn't confirm it. Finish on their page."
        case let r where r.count == 3 && r.hasPrefix("4"): "Their website refused. Try their page."
        case let r where r.count == 3 && r.hasPrefix("5"): "Their website had an error"
        case let r where r.hasPrefix("blocked"): "The link doesn't lead to a public website"
        default: "Couldn't reach their website"
        }
    }
}

public enum UnsubscribeState: Sendable, Equatable {
    case sending
    case done
    /// An email asking to unsubscribe was sent.
    case emailed
    case failed(String)
    /// Could be done, but you might miss this sender's other mail.
    case held(String)
    case ready
    /// Needs their web page or an email from you.
    case manual
}

/// One-click unsubscribing (RFC 8058): a fixed request to the link in the sender's
/// own email, with nothing about you beyond what the link holds.
enum OneClick {
    /// The status code, or what went wrong.
    static func send(_ link: String) async -> String {
        guard Unsubscribe.kind(link) == "https", let url = URL(string: link), let host = url.host(percentEncoded: false)
        else { return "bad link" }
        switch await Task.detached(operation: { isPublic(host) }).value {
        case nil: return "host not found"
        case false: return "blocked: not a public address"
        default: return await post(url)
        }
    }

    static func post(_ url: URL) async -> String {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 20
        let session = URLSession(configuration: c, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        r.httpBody = Data("List-Unsubscribe=One-Click".utf8)
        do {
            let (_, response) = try await session.bytes(for: r)  // the page itself isn't needed
            return "\((response as? HTTPURLResponse)?.statusCode ?? 0)"
        } catch { return "connection failed (\((error as NSError).code))" }
    }

    /// False if any address is on this Mac or its network, nil if there is none.
    static func isPublic(_ host: String) -> Bool? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "443", &hints, &list) == 0, let first = list else { return nil }
        defer { freeaddrinfo(first) }
        return sequence(first: first, next: { $0.pointee.ai_next }).allSatisfy { a in
            guard let s = a.pointee.ai_addr else { return false }
            if a.pointee.ai_family == AF_INET {
                return s.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { isPublic(UInt32(bigEndian: $0.pointee.sin_addr.s_addr)) }
            }
            let b = s.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr, Array.init) }
            let v4 = b[12...].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            if b[..<10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF { return isPublic(v4) }
            if b[..<12] == [0, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0] { return isPublic(v4) }  // NAT64
            return b[0] & 0xE0 == 0x20  // global unicast
        }
    }

    private static func isPublic(_ ip: UInt32) -> Bool {
        let (a, b) = (ip >> 24, ip >> 16 & 0xFF)
        return !(a == 0 || a == 10 || a == 127 || a >= 224 || (a == 100 && 64...127 ~= b) || (a == 169 && b == 254)
            || (a == 172 && 16...31 ~= b) || (a == 192 && b == 168) || (a == 198 && 18...19 ~= b))
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? { nil }
    }
}

extension ReviewService {
    public var unsubscribesByItself: Bool {
        get { config.autoUnsubscribe != false }
        set { config.autoUnsubscribe = newValue }
    }

    /// Changes when the list below would.
    public var unsubscribeVersion: [Int] {
        [actions.reduce(0) { $0 + $1.moved.count }, unsubscribed.count, unsubscribed.values.filter(\.succeeded).count, unsubscribing.count]
    }

    /// Senders of emails you deleted that still email you, and any already unsubscribed from.
    public func unsubscribeSenders() -> [UnsubscribeSender] {
        let deleted = pages.flatMap { rows($0.id, "deleted.jsonl") }
        let gone = Set(deleted.map(\.uid))
        let others = items.values.filter { unsubscribed[$0.address] != nil && !gone.contains($0.id) }.map(\.row)
        var kept: [String: Int] = [:]
        for i in items.values where !inFlight.contains(i.id) { kept[i.address, default: 0] += 1 }
        var newest: [String: Date] = [:]
        for i in items.values { newest[i.address] = max(newest[i.address] ?? .distantPast, i.row.date) }
        for r in deleted {
            let a = UnsubscribeSender.key(r.sender)
            newest[a] = max(newest[a] ?? .distantPast, r.date)
        }
        let cutoff = Date() - stoppedAfter
        return UnsubscribeSender.list(deleted + others).compactMap { s in
            var s = s
            // An old address has likely gone, and would only send back an error
            if let m = s.mail, m.date < cutoff { s.mail = nil }
            s.state = state(of: s, kept: kept[s.address] ?? 0)
            // Nothing to gain from a sender that stopped by itself
            if ![.done, .emailed, .sending].contains(s.state), newest[s.address] ?? .distantPast < cutoff { return nil }
            if s.state == .manual, s.mail == nil, s.web == nil { return nil }  // nothing you could do
            return s
        }
    }

    private func state(of s: UnsubscribeSender, kept: Int) -> UnsubscribeState {
        if unsubscribing.contains(s.address) { return .sending }
        if let r = unsubscribed[s.address] { return r.result == UnsubscribeResult.emailed ? .emailed : r.succeeded ? .done : .failed(r.problem) }
        guard s.oneClick != nil else { return .manual }
        if book.decisions[s.address] == .keep { return .held("You always keep this sender") }
        let domain = s.address.rpartition("@").1
        if config.whitelist.contains(where: { let w = $0.lowercased(); return domain == w || domain.hasSuffix("." + w) }) {
            return .held("You always keep this domain")
        }
        if Self.matters.matches("\(s.sender) \(s.address)".lowercased()) { return .held("Could be a debt, safety or government notice") }
        if book.decisions[s.address] != .everything, kept * 5 >= kept + s.count {
            return .held("Also sends mail worth keeping")
        }
        return .ready
    }

    private static let matters = Rx(
        #"\.gov\b|\.mil\b|govdelivery|emergency|\bdebt|collections? (agency|dep)|trueaccord|unifin|security-notification"#)

    /// After a delete: unsubscribes from its senders, unless you undo it first.
    func unsubscribe(after id: Int) {
        guard unsubscribesByItself, let a = book.actions.first(where: { $0.id == id }), a.notices != true, !a.moved.isEmpty else { return }
        let moved = Set(a.moved.map(\.uid))
        let addresses = Set(Set(a.moved.map(\.page)).flatMap { rows($0, "deleted.jsonl") }
            .filter { moved.contains($0.uid) }.map { UnsubscribeSender.key($0.sender) })
        let senders = unsubscribeSenders().filter { addresses.contains($0.address) && $0.state == .ready }
        send(senders, after: grace) { [weak self] in
            self?.book.actions.contains { $0.id == id && !$0.undone } == true && self?.isRestoring(id) == false
        }
    }

    /// Unsubscribes because you asked, whatever the state.
    public func unsubscribe(_ senders: [UnsubscribeSender]) { send(senders, after: .zero) { true } }

    public var sendsWithoutAsking: Bool {
        get { config.sendsWithoutAsking == true }
        set { config.sendsWithoutAsking = newValue }
    }

    public func mayReachAPerson(_ s: UnsubscribeSender) -> Bool { s.email?.mayReachAPerson(sender: s.address) ?? true }

    /// Checks the address, then sends unless it should ask you first; true if so.
    /// An address that can't get mail is reported, and nothing is sent. One that
    /// somebody may read always asks.
    public func startUnsubscribeEmail(_ s: UnsubscribeSender) async -> Bool {
        guard let mail = s.email, let link = s.mail, link.date >= Date() - stoppedAfter,
            unsubscribing.insert(s.address).inserted
        else { return false }
        let works = await takesMail(mail.domain)
        if works == false {
            record(s, UnsubscribeResult.notSent + "\(mail.domain) no longer takes email.", link)
            return false
        }
        unsubscribing.remove(s.address)
        if !sendsWithoutAsking || mayReachAPerson(s) { return true }
        sendUnsubscribeEmail(s)
        return false
    }

    /// Sends the email the sender's own link asks for, from this account.
    /// Only with your permission: see `startUnsubscribeEmail`.
    public func sendUnsubscribeEmail(_ s: UnsubscribeSender) {
        guard let mail = s.email, let link = s.mail, unsubscribing.insert(s.address).inserted else { return }
        let key = UUID()
        leaving[key] = Task {
            do {
                try await connect().send(mail)
                record(s, UnsubscribeResult.emailed, link)
            } catch { record(s, UnsubscribeResult.notSent + error.localizedDescription, link) }
            leaving[key] = nil
        }
    }

    private func send(_ senders: [UnsubscribeSender], after delay: Duration, if stillWanted: @escaping @MainActor () -> Bool) {
        let todo = senders.filter { $0.oneClick != nil && !unsubscribing.contains($0.address) }
        guard !todo.isEmpty else { return }
        unsubscribing.formUnion(todo.map(\.address))
        let key = UUID()
        leaving[key] = Task {
            try? await Task.sleep(for: delay)
            if stillWanted() {
                let request = unsubscriber
                await withTaskGroup(of: (UnsubscribeSender, String).self) { group in
                    var rest = todo[...]
                    func next() { if let s = rest.popFirst() { group.addTask { (s, await request(s.oneClick!.link)) } } }
                    for _ in 0..<4 { next() }
                    for await (s, result) in group {
                        record(s, result, s.oneClick!)
                        next()
                    }
                }
            }
            unsubscribing.subtract(todo.map(\.address))
            leaving[key] = nil
        }
    }

    private func record(_ s: UnsubscribeSender, _ result: String, _ used: (link: String, uid: String, date: Date)) {
        let r = UnsubscribeResult(
            address: s.address, name: s.name, host: URL(string: used.link)?.host() ?? "", uid: used.uid, result: result)
        try? JSON.append(r, to: files.unsubscribed)
        unsubscribed[s.address] = r
        unsubscribing.remove(s.address)
    }

    /// You finished on the sender's page.
    public func markUnsubscribed(_ s: UnsubscribeSender) {
        let r = UnsubscribeResult(address: s.address, name: s.name, host: "", uid: "", result: UnsubscribeResult.confirmed)
        try? JSON.append(r, to: files.unsubscribed)
        unsubscribed[s.address] = r
    }

    /// What became of unsubscribing after a decision, in a few words.
    public func unsubscribeNote(_ a: SenderAction) -> String? {
        guard let address = a.address, a.choice != .keep else { return nil }
        if unsubscribing.contains(address) { return "Unsubscribing…" }
        return unsubscribed[address].map { $0.result == UnsubscribeResult.emailed ? "Asked to unsubscribe" : $0.succeeded ? "Unsubscribed" : "Couldn't unsubscribe" }
    }
}
