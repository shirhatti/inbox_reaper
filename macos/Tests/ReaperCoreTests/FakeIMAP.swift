import Foundation
import Network

@testable import ReaperCore

/// A small in-memory IMAP server on 127.0.0.1.
final class FakeIMAP: @unchecked Sendable {
    let lock = NSLock()
    var inbox: [Int: String] = [:]
    var trash: [Int: String] = [:]  // by UID there
    var move = true
    var archive: [Int: String] = [:]  // everything, as in Gmail's All Mail; none hides the folder
    var sent: [Int: String] = [:]
    var received: [Int: String] = [:]  // INTERNALDATE by UID
    var structures: [Int: String] = [:]  // BODYSTRUCTURE by UID in the archive
    private var current: [Int: String] { folder == "All" ? archive : folder == "Sent" ? sent : folder == "Trash" ? trash : inbox }
    private var folder = "INBOX"
    var validity = 7
    var commands: [String] = []
    var refuseCopy = false
    var uidplus = true
    var password: String?  // sign in with this instead of a token
    var marksTrash = true
    var smtp: SMTPServer?
    var trouble: [String: Int] = [:]  // refuse this many of a command as a temporary fault
    var busy: [String: Int] = [:]  // the same, for sending too much
    var dropFetches = 0  // close the connection on this many FETCHes
    private var flagged: Set<Int> = []
    private var listener: NWListener!
    private(set) var port: UInt16 = 0

    init(_ inbox: [Int: String]) async throws {
        self.inbox = inbox
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: p)
        listener.newConnectionHandler = { [weak self] c in
            c.start(queue: .global())
            self?.send(c, "* OK ready\r\n")
            self?.read(c, Data())
        }
        port = await withCheckedContinuation { k in
            listener.stateUpdateHandler = { [listener] s in
                if case .ready = s {
                    listener!.stateUpdateHandler = nil
                    k.resume(returning: listener!.port!.rawValue)
                }
            }
            listener.start(queue: .global())
        }
    }

    var moveBatch = 50  // what the app is told; `copyLimit` is what's enforced
    var copyLimit = Int.max
    var unreadable: Set<Int> = []  // a FETCH with one of these fails
    var mailbox: Mailbox {
        var server = MailServer(host: "127.0.0.1", port: port, tls: false, password: password != nil, smtp: smtp)
        server.moveBatch = moveBatch
        return Mailbox(server: server, user: "me@example.com") { _ in "token" }
    }

    func seen(_ prefix: String) -> [String] { lock.withLock { commands.filter { $0.contains(prefix) } } }

    private func send(_ c: NWConnection, _ s: String) {
        c.send(content: Data(s.utf8), completion: .contentProcessed { _ in })
    }

    private func read(_ c: NWConnection, _ have: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] d, _, _, _ in
            guard let self, let d else { return }
            var buf = have + d
            while let r = buf.range(of: Data("\r\n".utf8)) {
                let line = String(decoding: buf[buf.startIndex..<r.lowerBound], as: UTF8.self)
                buf = Data(buf[r.upperBound...])
                guard let reply = self.lock.withLock({ self.handle(line) }) else {
                    c.cancel()
                    return
                }
                self.send(c, reply)
            }
            self.read(c, buf)
        }
    }

    private func handle(_ line: String) -> String? {
        let w = line.components(separatedBy: " ")
        let (tag, rest) = (w[0], w.dropFirst().joined(separator: " "))
        commands.append(rest)
        let ok = "\(tag) OK done\r\n"
        if let verb = trouble.first(where: { $0.value > 0 && rest.hasPrefix($0.key) })?.key {
            trouble[verb]! -= 1
            return "\(tag) NO [SERVERBUG] \(verb) Server error - Please try again later\r\n"
        }
        if let verb = busy.first(where: { $0.value > 0 && rest.hasPrefix($0.key) })?.key {
            busy[verb]! -= 1
            return "\(tag) NO [LIMIT] \(verb) Rate limit hit.\r\n"
        }
        func uids(_ s: String) -> [Int] { s.components(separatedBy: ",").compactMap(Int.init) }
        if let password, rest.hasPrefix("AUTHENTICATE") {
            let good = "AUTHENTICATE PLAIN " + Data("\0me@example.com\0\(password)".utf8).base64EncodedString()
            return rest == good ? ok : "\(tag) NO [AUTHENTICATIONFAILED] wrong\r\n"
        }
        if rest.hasPrefix("CAPABILITY") { return "* CAPABILITY IMAP4rev1 QUOTA\(uidplus ? " UIDPLUS" : "")\(move ? " MOVE" : "")\r\n" + ok }
        if rest.hasPrefix("EXAMINE") || rest.hasPrefix("SELECT") {
            folder = rest.contains("Trash") ? "Trash" : rest.contains("All Mail") ? "All" : rest.contains("Sent") ? "Sent" : "INBOX"
            return "* OK [UIDVALIDITY \(folder == "Trash" ? 70 : folder == "All" ? 9 : validity)] ok\r\n" + ok
        }
        if rest.hasPrefix("UID SEARCH") {
            return "* SEARCH \(inbox.keys.sorted().map(String.init).joined(separator: " "))\r\n" + ok
        }
        if rest.hasPrefix("LIST") {
            return "* LIST (\\HasNoChildren) \"/\" \"INBOX\"\r\n* LIST (\\HasNoChildren\(marksTrash ? " \\Trash" : "")) \"/\" \"\(marksTrash ? "[Gmail]/" : "")Trash\"\r\n"
                + (archive.isEmpty ? "" : "* LIST (\\HasNoChildren \\All) \"/\" \"[Gmail]/All Mail\"\r\n* LIST (\\HasNoChildren \\Sent) \"/\" \"[Gmail]/Sent Mail\"\r\n") + ok
        }
        if rest.hasPrefix("GETQUOTAROOT") { return "* QUOTAROOT \"INBOX\" \"\"\r\n* QUOTA \"\" (STORAGE 14000000 15728640)\r\n" + ok }
        if rest.hasSuffix("(UID RFC822.SIZE)") {
            return current.keys.sorted().map { "* 1 FETCH (UID \($0) RFC822.SIZE \(current[$0]!.utf8.count))\r\n" }.joined() + ok
        }
        if rest.hasSuffix("(UID INTERNALDATE RFC822.SIZE)") {
            return current.keys.sorted().map { "* 1 FETCH (UID \($0) INTERNALDATE \"\(received[$0] ?? " 6-Jan-2020 10:00:00 +0000")\" RFC822.SIZE \(current[$0]!.utf8.count))\r\n" }.joined() + ok
        }
        if rest.hasSuffix("(UID BODYSTRUCTURE)") {
            return uids(w[3]).filter { current[$0] != nil }.map { "* 1 FETCH (UID \($0) BODYSTRUCTURE (\(structures[$0] ?? "\"text\" \"plain\"")))\r\n" }.joined() + ok
        }
        if rest.hasSuffix("(UID FLAGS)") {
            return uids(w[3]).filter { current[$0] != nil }.map { "* 1 FETCH (UID \($0) FLAGS ())\r\n" }.joined() + ok
        }
        if rest.hasPrefix("UID FETCH") {
            if dropFetches > 0 {
                dropFetches -= 1
                return nil
            }
            if !unreadable.isDisjoint(with: uids(w[3])) { return "\(tag) NO [SERVERBUG] UID FETCH Server error\r\n" }
            return uids(w[3]).compactMap { u in
                current[u].map { "* 1 FETCH (\(received[u].map { "INTERNALDATE \"\($0)\" " } ?? "")BODY[] {\($0.utf8.count)}\r\n\($0) UID \(u))\r\n" }
            }.joined() + ok
        }
        if rest.hasPrefix("UID COPY") {
            if refuseCopy { return "\(tag) NO quota\r\n" }
            if uids(w[3]).count > copyLimit { return "\(tag) NO [LIMIT] UID COPY Rate limit hit.\r\n" }
            return copy(uids(w[3]), tag)
        }
        if rest.hasPrefix("UID MOVE") {
            let reply = copy(uids(w[3]), tag, to: rest)
            for u in uids(w[3]) { if folder == "Trash" { trash[u] = nil } else { archive[u] = nil } }
            return reply
        }
        if rest.hasPrefix("UID STORE") {
            flagged.formUnion(uids(w[3]))
            return ok
        }
        if rest.hasPrefix("UID EXPUNGE") {
            precondition(folder == "INBOX", "never expunge from Trash")
            for u in uids(w[3]) where flagged.contains(u) { inbox[u] = nil }
            return ok
        }
        return ok
    }

    /// Copies between the INBOX and Trash; Trash numbers start at 501.
    private func copy(_ uids: [Int], _ tag: String, to: String = "") -> String {
        var pairs: [(Int, Int)] = []
        for u in uids {
            if folder == "INBOX" || folder == "All", let m = current[u] {
                let new = (trash.keys.max() ?? 500) + 1
                trash[new] = m
                pairs.append((u, new))
            } else if folder == "Trash", to.contains("All Mail"), let m = trash[u] {
                let new = (archive.keys.max() ?? 0) + 100
                archive[new] = m
                pairs.append((u, new))
            } else if folder == "Trash", let m = trash[u] {
                let new = (inbox.keys.max() ?? 0) + 100
                inbox[new] = m
                pairs.append((u, new))
            }
        }
        func set(_ x: [Int]) -> String { x.map(String.init).joined(separator: ",") }
        let code = pairs.isEmpty ? "" : "[COPYUID \(folder != "Trash" ? 70 : to.contains("All Mail") ? 9 : validity) \(set(pairs.map(\.0))) \(set(pairs.map(\.1)))] "
        return "\(tag) OK \(code)done\r\n"
    }
}
