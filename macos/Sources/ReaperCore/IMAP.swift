import Foundation
import Network

public struct MailServer: Sendable {
    public var host: String
    public var port: UInt16 = 993
    public var tls = true
    /// Takes an app password rather than an OAuth token.
    public var password = false
    /// Where the account sends from.
    public var smtp: SMTPServer?
    /// The most emails to move in one command, and the pause between moves.
    public var moveBatch = 50
    public var moveGap: Duration = .zero
    public init(host: String, port: UInt16 = 993, tls: Bool = true, password: Bool = false, smtp: SMTPServer? = nil) {
        self.smtp = smtp
        self.host = host
        self.port = port
        self.tls = tls
        self.password = password
    }
}

struct Copies: Sendable {
    var validity: String?
    var uids: [String: String] = [:]
}

struct IMAPError: LocalizedError {
    var message: String
    var reconnect = true  // worth a fresh connection and one retry
    var temporary: Temporary?  // the server refused, but says it may not next time (RFC 5530)
    enum Temporary { case fault, busy }
    var errorDescription: String? { message }
}

/// Resumes a continuation at most once.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Error>?
    init(_ c: CheckedContinuation<Void, Error>) { waiting = c }
    func finish(_ error: Error?) {
        let c = lock.withLock {
            defer { waiting = nil }
            return waiting
        }
        if let error { c?.resume(throwing: error) } else { c?.resume() }
    }
}

/// One IMAP connection. Commands run one at a time; callers serialize.
final class IMAPConnection: @unchecked Sendable {
    /// An untagged response: its text, with literals taken out into `literals`.
    struct Response {
        var text = ""
        var literals: [Data] = []
    }

    private let connection: NWConnection
    private let password: Bool
    private var buffer = Data()
    private var tag = 0
    private(set) var capabilities: Set<String> = []
    static let timeout: TimeInterval = 120
    private static let fault = Rx(#"^NO \[SERVERBUG\]"#, ignoreCase: true)
    /// The standard codes, then how Gmail and Outlook say it.
    private static let busy = Rx(
        #"^NO \[(LIMIT|UNAVAILABLE|INUSE)\]|^(NO|BAD) .*(command or bandwidth limits|request is throttled)"#, ignoreCase: true)
    /// How long to wait before sending a temporarily refused command again.
    /// The server did nothing, so sending just that command again is safe.
    var patience: [Duration] = []
    var onWait: (@Sendable (Duration) -> Void)?

    init(_ server: MailServer) {
        password = server.password
        connection = NWConnection(
            host: .init(server.host), port: .init(rawValue: server.port)!, using: server.tls ? .tls : .tcp)
    }

    func close() { connection.cancel() }

    func open(user: String, secret: String) async throws {
        try await deadline { [self] in
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let once = Once(c)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.finish(nil)
                    case .failed(let e), .waiting(let e):
                        once.finish(IMAPError(message: "Can't reach the mail server: \(e.localizedDescription)"))
                    case .cancelled: once.finish(IMAPError(message: "The mail server didn't answer in time"))
                    default: break
                    }
                }
                connection.start(queue: .global())
            }
            let greeting = try await response()
            guard greeting.text.hasPrefix("* OK") else {
                throw IMAPError(message: "The mail server refused the connection: \(greeting.text)")
            }
        }
        let (method, auth) = password
            ? ("PLAIN", "\u{0}\(user)\u{0}\(secret)")
            : ("XOAUTH2", "user=\(user)\u{1}auth=Bearer \(secret)\u{1}\u{1}")
        do {
            _ = try await command("AUTHENTICATE \(method) \(Data(auth.utf8).base64EncodedString())")
        } catch let e as IMAPError where !e.reconnect && e.temporary == nil {
            throw IMAPError(
                message: password
                    ? "The mail server rejected the app password. Check it, or create a new one and enter it in Settings."
                    : "The mail server rejected the sign-in. Sign in again in Settings.", reconnect: false)
        }
        for r in try await command("CAPABILITY") where r.text.uppercased().hasPrefix("* CAPABILITY") {
            capabilities.formUnion(r.text.uppercased().words)
        }
    }

    /// Sends a command and returns its responses, the final OK last; throws unless OK.
    @discardableResult
    func command(_ line: String) async throws -> [Response] {
        for delay in patience {
            do { return try await once(line) } catch let e as IMAPError where e.temporary != nil {
                // A FETCH may fail over one bad email: the caller tries them singly
                if e.temporary == .fault, line.hasPrefix("UID FETCH") { throw e }
                onWait?(delay)
                try await Task.sleep(for: delay)
            }
        }
        return try await once(line)
    }

    private func once(_ line: String) async throws -> [Response] {
        tag += 1
        let id = "R\(tag)"
        return try await deadline { [self] in
            try await send("\(id) \(line)\r\n")
            var out: [Response] = []
            while true {
                let r = try await response()
                if r.text.hasPrefix("+") {
                    try await send("\r\n")  // a failed AUTHENTICATE wants an empty reply
                } else if r.text.hasPrefix(id + " ") {
                    let status = r.text.dropFirst(id.count + 1)
                    guard status.uppercased().hasPrefix("OK") else {
                        let verb = line.words.prefix(2).joined(separator: " ")
                        throw IMAPError(
                            message: "The mail server said no to \(verb): \(status)", reconnect: false,
                            temporary: Self.fault.matches(String(status)) ? .fault : Self.busy.matches(String(status)) ? .busy : nil)
                    }
                    return out + [r]
                } else {
                    if r.text.uppercased().hasPrefix("* BYE"), !line.hasPrefix("LOGOUT") {
                        throw IMAPError(message: "The mail server closed the connection")
                    }
                    out.append(r)
                }
            }
        }
    }

    /// Cancels the connection, failing any pending read, when `body` takes too long.
    private func deadline<T>(_ body: () async throws -> T) async throws -> T {
        let timer = DispatchWorkItem { [connection] in connection.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.timeout, execute: timer)
        defer { timer.cancel() }
        return try await body()
    }

    private func send(_ s: String) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(
                content: Data(s.utf8),
                completion: .contentProcessed { e in
                    if let e { c.resume(throwing: IMAPError(message: e.localizedDescription)) } else { c.resume() }
                })
        }
    }

    private func more() async throws {
        if buffer.startIndex != 0 { buffer = Data(buffer) }
        let chunk: Data = try await withCheckedThrowingContinuation { c in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { data, _, _, error in
                if let data, !data.isEmpty {
                    c.resume(returning: data)
                } else {
                    c.resume(throwing: IMAPError(message: error?.localizedDescription ?? "The mail server closed the connection"))
                }
            }
        }
        buffer.append(chunk)
    }

    private func line() async throws -> String {
        var searched = 0
        while true {
            if let nl = buffer[(buffer.startIndex + searched)...].firstIndex(of: 0x0A) {
                var l = buffer[buffer.startIndex..<nl]
                if l.last == 0x0D { l.removeLast() }
                let s = String(decoding: l, as: UTF8.self)
                buffer = buffer[(nl + 1)...]  // no copy: a big folder is many short lines
                return s
            }
            searched = buffer.count
            try await more()
        }
    }

    private static let literal = Rx(#"\{(\d+)\+?\}$"#)

    private func response() async throws -> Response {
        var r = Response()
        while true {
            let l = try await line()
            r.text += l
            guard let n = Self.literal.groups(l).flatMap({ Int($0[1]) }) else { return r }
            while buffer.count < n { try await more() }
            r.literals.append(Data(buffer.prefix(n)))
            buffer = Data(buffer.dropFirst(n))
        }
    }
}

/// The mailbox operations the app needs, over one shared connection that is
/// reopened (once) when it drops.
public actor Mailbox {
    public typealias Token = @Sendable (_ email: String) async throws -> String

    nonisolated let server: MailServer
    private let user: String
    private let token: Token
    private var connection: IMAPConnection?
    private var opened: String?  // the EXAMINE or SELECT in effect
    private var tail: Task<Void, Never>?
    private var patience: [Duration] = []
    private var onWait: (@Sendable (Duration) -> Void)?
    static let fetchBatch = 25

    public init(server: MailServer, user: String, token: @escaping Token) {
        self.server = server
        self.user = user
        self.token = token
    }

    /// From now on, waits this long before each retry of a command the server
    /// refused for now, calling `onWait` first.
    func bePatient(_ delays: [Duration], onWait: @escaping @Sendable (Duration) -> Void) {
        patience = delays
        self.onWait = onWait
    }

    /// Runs `body` again after each of these waits while the server has trouble.
    /// For reading only: a single FETCH isn't retried, as one bad email can fail it.
    nonisolated func patiently<T: Sendable>(_ delays: [Duration], _ body: (Mailbox) async throws -> T) async throws -> T {
        for delay in delays {
            do { return try await body(self) } catch let e as IMAPError where e.temporary == .fault {
                await onWait?(delay)
                try await Task.sleep(for: delay)
            }
        }
        return try await body(self)
    }

    public func close() {
        connection?.close()
        connection = nil
        opened = nil
    }

    /// Sends an email from this account, on a connection of its own.
    func send(_ mail: UnsubscribeEmail) async throws {
        guard let smtp = server.smtp else { throw ReaperError("This account can't send email") }
        try await SMTPConnection(smtp).send(mail, from: user, secret: try await token(user), password: server.password)
    }

    /// Runs `body` after every earlier operation, reconnecting once if needed.
    func exclusive<T: Sendable>(
        _ open: String, _ body: @escaping @Sendable (IMAPConnection) async throws -> T
    ) async throws -> T {
        let before = tail
        let work = Task<T, Error> {
            await before?.value
            try Task.checkCancellation()
            do {
                return try await body(try await self.ready(open))
            } catch let e as IMAPError where e.reconnect {
                self.close()
                return try await body(try await self.ready(open))
            }
        }
        tail = Task { _ = try? await work.value }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private func ready(_ open: String) async throws -> IMAPConnection {
        let c: IMAPConnection
        if let connection {
            c = connection
        } else {
            c = IMAPConnection(server)
            do { try await c.open(user: user, secret: try await token(user)) } catch {
                c.close()
                throw error
            }
            connection = c
            opened = nil
        }
        c.patience = patience
        c.onWait = onWait
        if open.isEmpty {
            opened = nil  // the body opens a folder itself
        } else if opened != open {
            opened = nil
            try await c.command("\(open) INBOX")
            opened = open
        }
        return c
    }

    static let validity = Rx(#"UIDVALIDITY (\d+)"#)
    static let uid = Rx(#"\bUID (\d+)"#)

    /// The INBOX's UIDVALIDITY and every UID in it, ascending. Read-only.
    public func inbox() async throws -> (validity: String?, uids: [Int]) {
        try await exclusive("EXAMINE") { c in
            // Re-open for a current UIDVALIDITY and message list
            let open = try await c.command("EXAMINE INBOX")
            let validity = open.lazy.compactMap { Self.validity.groups($0.text)?[1] }.first
            let uids = try await c.command("UID SEARCH ALL")
                .filter { $0.text.uppercased().hasPrefix("* SEARCH") }
                .flatMap { $0.text.words.compactMap(Int.init) }
            return (validity, uids.sorted())
        }
    }

    struct Message: Sendable {
        var raw: Data
        var arrived: Date?  // when the server got it
    }

    /// Whole messages by UID, or just their From and Subject, without marking
    /// them read. Missing UIDs are left out.
    func fetch(_ uids: [String], headersOnly: Bool = false) async throws -> [String: Data] {
        try await messages(uids, headersOnly: headersOnly).mapValues(\.raw)
    }

    /// The same, with when each arrived.
    func messages(_ uids: [String], headersOnly: Bool = false) async throws -> [String: Message] {
        if uids.isEmpty { return [:] }
        let part = headersOnly ? "HEADER.FIELDS (FROM SUBJECT)" : ""
        return try await exclusive("EXAMINE") { c in
            func get(_ set: String) async throws -> [String: Message] {
                var out: [String: Message] = [:]
                for r in try await c.command("UID FETCH \(set) (UID INTERNALDATE BODY.PEEK[\(part)])") {
                    if let uid = Self.uid.groups(r.text)?[1], let raw = r.literals.first { out[uid] = Message(raw: raw, arrived: Self.received(r.text)) }
                }
                return out
            }
            do { return try await get(uids.joined(separator: ",")) } catch let e as IMAPError where !e.reconnect && e.temporary != .busy {
                var out: [String: Message] = [:]
                var trouble: IMAPError?
                for u in uids {
                    do { out.merge(try await get(u)) { a, _ in a } } catch let e as IMAPError where !e.reconnect {
                        if e.temporary != nil { trouble = e }
                    }
                }
                // One email the server can't read is left out; all of them means it's down
                if out.isEmpty, let trouble { throw trouble }
                return out
            }
        }
    }

    static let size = Rx(#"\bRFC822\.SIZE (\d+)"#, ignoreCase: true)
    private static let quota = Rx(#"^\* QUOTA .*\bSTORAGE (\d+) (\d+)"#, ignoreCase: true)

    /// Bytes of every INBOX email by UID, and when the server got it. One
    /// standard request for the whole folder; reads no message.
    func overview() async throws -> (sizes: [String: Int], dates: [String: Date]) {
        try await exclusive("EXAMINE") { c in
            var sizes: [String: Int] = [:]
            var dates: [String: Date] = [:]
            for r in try await c.command("UID FETCH 1:* (UID INTERNALDATE RFC822.SIZE)") {
                guard let uid = Self.uid.groups(r.text)?[1] else { continue }
                if let n = Self.size.groups(r.text).flatMap({ Int($0[1]) }) { sizes[uid] = n }
                dates[uid] = Self.received(r.text)
            }
            return (sizes, dates)
        }
    }

    private static let internalDate = Rx(#"INTERNALDATE "\s*(\d+)-(\w{3})-(\d{4}) (\d\d):(\d\d):(\d\d) ([+-])(\d\d)(\d\d)""#, ignoreCase: true)
    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// By hand: a date formatter takes far longer over 100,000 emails.
    static func received(_ line: String) -> Date? {
        guard let g = internalDate.groups(line), let month = months.firstIndex(of: g[2].lowercased()) else { return nil }
        let n = [1, 3, 4, 5, 6, 8, 9].map { Int(g[$0]) ?? 0 }
        // Days since 1970, counting years from March
        let m = (month + 10) % 12
        let y = n[1] - (month < 2 ? 1 : 0)
        let days = 365 * y + y / 4 - y / 100 + y / 400 + (m * 306 + 5) / 10 + n[0] - 1 - 719_468
        let offset = (n[5] * 60 + n[6]) * 60 * (g[7] == "-" ? -1 : 1)
        return Date(timeIntervalSince1970: Double(days * 86400 + n[2] * 3600 + n[3] * 60 + n[4] - offset))
    }

    /// The account's storage in bytes, or nil if the server doesn't offer the
    /// standard QUOTA extension (RFC 9208).
    func quota() async throws -> (used: Int, limit: Int)? {
        try await exclusive("EXAMINE") { c in
            guard c.capabilities.contains("QUOTA") else { return nil }
            for r in try await c.command("GETQUOTAROOT INBOX") {
                // In units of 1,024 bytes
                if let g = Self.quota.groups(r.text), let used = Int(g[1]), let limit = Int(g[2]), limit > 0 { return (used * 1024, limit * 1024) }
            }
            return nil
        }
    }

    static let listed = Rx(#"^\* LIST \(([^)]*)\) (?:"[^"]*"|NIL) (.+)$"#, ignoreCase: true)

    private static let copied = Rx(#"COPYUID (\d+) ([\d:,]+) ([\d:,]+)"#)

    /// Where copied messages went: the folder's UIDVALIDITY and old to new UIDs.
    static func copies(_ responses: [IMAPConnection.Response]) -> Copies {
        func expand(_ set: String) -> [Int] {
            set.split(separator: ",").flatMap { part -> [Int] in
                let ends = part.split(separator: ":").compactMap { Int($0) }
                guard let a = ends.first, let b = ends.last, abs(b - a) < 100_000 else { return [] }
                return Array(min(a, b)...max(a, b))
            }
        }
        var out = Copies()
        for r in responses {
            guard let g = copied.groups(r.text) else { continue }
            let (from, to) = (expand(g[2]), expand(g[3]))
            guard from.count == to.count else { continue }
            out.validity = g[1]
            for (a, b) in zip(from, to) { out.uids[String(a)] = String(b) }
        }
        return out
    }

    static func trash(_ c: IMAPConnection) async throws -> String {
        var trash: String?
        var named: String?  // for servers that don't say which folder is Trash
        for f in try await folders(c) {
            if f.flags.contains("\\trash") { trash = f.name }
            if ["trash", "\"trash\""].contains(f.name.lowercased()) { named = f.name }
        }
        guard let trash = trash ?? named else { throw IMAPError(message: "No Trash folder found; nothing was moved", reconnect: false) }
        return trash
    }

    /// Puts messages from the Trash folder back in the INBOX, or `folder`, and returns their
    /// new UIDs there. Never expunges: that would destroy the message in Gmail.
    func restore(_ uids: [String], validity: String, to folder: String = "INBOX") async throws -> [String: String] {
        if uids.isEmpty { return [:] }
        guard uids.allSatisfy({ Int($0) != nil }) else { throw ReaperError("not a message number") }
        let set = uids.joined(separator: ",")
        return try await exclusive("") { c in
            let open = try await c.command("SELECT \(try await Self.trash(c))")
            guard open.lazy.compactMap({ Self.validity.groups($0.text)?[1] }).first == validity else {
                throw IMAPError(message: "The mail server renumbered the Trash folder. Restore these emails from Trash in your mail app.", reconnect: false)
            }
            let verb = c.capabilities.contains("MOVE") ? "MOVE" : "COPY"
            return Self.copies(try await c.command("UID \(verb) \(set) \(folder)")).uids
        }
    }

    /// Moves messages to the Trash folder and returns where they went. Nothing
    /// is removed from the INBOX unless the copy to Trash succeeded.
    func moveToTrash(_ uids: [String]) async throws -> Copies {
        if uids.isEmpty { return Copies() }
        guard uids.allSatisfy({ Int($0) != nil }) else { throw ReaperError("not a message number") }
        let set = uids.joined(separator: ",")
        return try await exclusive("SELECT") { c in
            guard c.capabilities.contains("UIDPLUS") else {
                throw IMAPError(message: "This mail server can't delete chosen messages only; nothing was deleted", reconnect: false)
            }
            let trash = try await Self.trash(c)
            let copies = Self.copies(try await c.command("UID COPY \(set) \(trash)"))
            try await c.command("UID STORE \(set) +FLAGS (\\Deleted)")
            try await c.command("UID EXPUNGE \(set)")
            return copies
        }
    }
}
