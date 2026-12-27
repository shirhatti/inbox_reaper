import Foundation

public struct SMTPServer: Sendable {
    public enum Security: Sendable { case tls, startTLS, none }
    public var host: String
    public var port: Int
    public var security: Security
    public init(host: String, port: Int = 465, security: Security = .tls) {
        self.host = host
        self.port = port
        self.security = security
    }
}

/// The email an unsubscribe link of the `mailto:` kind asks for.
public struct UnsubscribeEmail: Sendable, Equatable {
    public var to: String
    public var subject = "unsubscribe"
    public var body = "unsubscribe"

    /// Nil unless it's one plain address. Only the subject and text are taken from
    /// the link: other fields could copy in more people.
    public init?(_ link: String) {
        guard Unsubscribe.kind(link) == "mailto", let colon = link.firstIndex(of: ":") else { return nil }
        let parts = link[link.index(after: colon)...].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard let address = String(parts[0]).removingPercentEncoding, Self.isPlain(address) else { return nil }
        to = address
        for field in (parts.count > 1 ? parts[1] : "").split(separator: "&") {
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, let value = String(pair[1]).removingPercentEncoding, !value.stripped.isEmpty else { continue }
            switch pair[0].lowercased() {
            case "subject":
                guard !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return nil }
                subject = value
            case "body": body = value
            default: break
            }
        }
    }

    private static let plain = Rx(#"^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$"#)
    static func isPlain(_ address: String) -> Bool {
        address.utf8.count <= 254 && !address.contains(where: \.isNewline) && plain.matches(address)
    }

    private static let automatic = Rx(
        #"unsub|leave|remov|opt-?out|bounce|request|sign-?off|list|reply|abuse|spam|fbl|[0-9a-f]{8}|(?:[0-9][^0-9@]*){5}@|^[^@]{25}"#)

    /// The address isn't clearly a mailing system's, so somebody may read it.
    func mayReachAPerson(sender: String) -> Bool {
        to.lowercased() == sender.lowercased() || !Self.automatic.matches(to.lowercased())
    }

    public var domain: String { to.rpartition("@").1 }

    /// Tracking addresses can be hundreds of characters long.
    public var shortTo: String {
        let name = to.rpartition("@").0
        return name.count > 24 ? "\(name.prefix(16))…@\(domain)" : to
    }

    func message(from: String, date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss +0000"
        return [
            "From: <\(from)>", "To: <\(to)>", "Subject: \(Self.header(subject))", "Date: \(f.string(from: date))",
            "Message-ID: <\(UUID().uuidString.lowercased())@\(from.rpartition("@").1)>", "MIME-Version: 1.0",
            "Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: base64", "",
            Data(body.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed]),
        ].joined(separator: "\r\n") + "\r\n"
    }

    /// As it is when a mail server takes it so, else in encoded words (RFC 2047).
    private static func header(_ s: String) -> String {
        if s.utf8.count <= 900, s.utf8.allSatisfy({ $0 < 128 }), !s.contains("=?") { return s }
        var words: [String] = []
        var part = ""
        for c in s {
            if part.utf8.count + c.utf8.count > 45 {
                words.append(part)
                part = ""
            }
            part.append(c)
        }
        return (words + [part]).map { "=?utf-8?B?\(Data($0.utf8).base64EncodedString())?=" }.joined(separator: "\r\n ")
    }
}

/// Sends one email, then hangs up.
final class SMTPConnection {
    private let server: SMTPServer
    private let session = URLSession(configuration: .ephemeral)
    private let stream: URLSessionStreamTask
    private var buffer = Data()
    private static let timeout: TimeInterval = 30

    init(_ server: SMTPServer) {
        self.server = server
        stream = session.streamTask(withHostName: server.host, port: server.port)
    }

    /// Connects, over TLS unless the server is a test's, and returns what it offers.
    @discardableResult
    func open() async throws -> String {
        if server.security == .tls { stream.startSecureConnection() }
        stream.resume()
        try await expect(220)
        var offers = try await command("EHLO [127.0.0.1]", 250)
        if server.security == .startTLS {
            try await command("STARTTLS", 220)
            buffer = Data()  // nothing said before encryption counts
            stream.startSecureConnection()
            offers = try await command("EHLO [127.0.0.1]", 250)
        }
        return offers
    }

    func close() {
        stream.cancel()
        session.invalidateAndCancel()
    }

    func send(_ mail: UnsubscribeEmail, from user: String, secret: String, password: Bool) async throws {
        guard UnsubscribeEmail.isPlain(user) else { throw ReaperError("Can't send from \(user)") }
        defer { close() }
        try await open()
        let (method, auth) = password
            ? ("PLAIN", "\u{0}\(user)\u{0}\(secret)")
            : ("XOAUTH2", "user=\(user)\u{1}auth=Bearer \(secret)\u{1}\u{1}")
        do {
            try await command("AUTH \(method) \(Data(auth.utf8).base64EncodedString())", 235)
        } catch is Refusal { throw ReaperError("The mail server rejected the sign-in. Sign in again in Settings.") }
        do {
            try await command("MAIL FROM:<\(user)>", 250)
            try await command("RCPT TO:<\(mail.to)>", 250)
            try await command("DATA", 354)
            try await command(mail.message(from: user) + ".", 250)
        } catch let r as Refusal { throw ReaperError("The mail server refused it: \(r.text.prefix(200))") }
        try? await write("QUIT\r\n")
    }

    private struct Refusal: Error { var text: String }

    @discardableResult
    private func command(_ line: String, _ code: Int) async throws -> String {
        try await write(line + "\r\n")
        return try await expect(code)
    }

    private func write(_ s: String) async throws {
        do { try await stream.write(Data(s.utf8), timeout: Self.timeout) } catch { throw Self.unreachable(error) }
    }

    /// A whole reply; throws unless it has this code.
    @discardableResult
    private func expect(_ code: Int) async throws -> String {
        var text: [String] = []
        while true {
            let line = try await line()
            text.append(String(line.dropFirst(4)))
            if line.dropFirst(3).first == "-" { continue }
            // A refused OAuth sign-in explains itself, then waits for an empty line
            if line.hasPrefix("334"), code == 235 {
                try await write("\r\n")
                text = []
                continue
            }
            guard line.hasPrefix("\(code)") else { throw Refusal(text: text.joined(separator: " ")) }
            return text.joined(separator: "\n")
        }
    }

    private func line() async throws -> String {
        while true {
            if let end = buffer.firstRange(of: Data("\r\n".utf8)) {
                defer { buffer.removeSubrange(buffer.startIndex..<end.upperBound) }
                return String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
            }
            guard buffer.count < 100_000 else { throw ReaperError("The mail server sent something unexpected") }
            let (data, ended): (Data?, Bool)
            do { (data, ended) = try await stream.readData(ofMinLength: 1, maxLength: 16384, timeout: Self.timeout) } catch {
                throw Self.unreachable(error)
            }
            if let data { buffer += data }
            if ended, data?.isEmpty != false { throw ReaperError("The mail server closed the connection") }
        }
    }

    private static func unreachable(_ e: Error) -> ReaperError { ReaperError("Can't reach the mail server: \(e.localizedDescription)") }
}
