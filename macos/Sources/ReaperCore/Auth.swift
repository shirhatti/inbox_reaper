import CryptoKit
import Foundation
import Network
import Security

public enum Keychain {
    public static let service = "com.shirhatti.inbox-reaper"

    public static func read(service: String = Keychain.service, account: String) throws -> Data? {
        let q: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
            kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw failure(status) }
        return out as? Data
    }

    /// Whether an item exists, without asking for its contents (so no prompt).
    public static func exists(service: String = Keychain.service, account: String) -> Bool {
        let q: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
        ]
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    public static func write(_ data: Data, account: String) throws {
        let q: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
        ]
        var status = SecItemUpdate(q as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(q.merging([kSecValueData: data]) { a, _ in a } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw failure(status) }
    }

    public static func delete(account: String) {
        SecItemDelete(
            [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
                as CFDictionary)
    }

    private static func failure(_ s: OSStatus) -> ReaperError {
        ReaperError("Keychain: \(SecCopyErrorMessageString(s, nil) as String? ?? "error \(s)")")
    }
}

public enum Provider: String, Codable, Sendable {
    case gmail, outlook, aol

    public init?(email: String) {
        switch email.lowercased().rpartition("@").1 {
        case "gmail.com", "googlemail.com": self = .gmail
        case "outlook.com", "hotmail.com", "live.com": self = .outlook
        case "aol.com", "aim.com": self = .aol
        default: return nil
        }
    }

    public var server: MailServer {
        switch self {
        case .gmail: MailServer(host: "imap.gmail.com", smtp: SMTPServer(host: "smtp.gmail.com"))
        case .outlook: 
            MailServer(
                host: "outlook.office365.com",
                smtp: SMTPServer(host: "smtp-mail.outlook.com", port: 587, security: .startTLS))
        // imap.aol.com shows only 10,000 emails per folder; this one is for reading them all
        case .aol: 
            {
                var s = MailServer(host: "export.imap.aol.com", password: true, smtp: SMTPServer(host: "smtp.aol.com"))
                // AOL publishes no limit. It refused copies of 33 or more, seconds apart from taking 15.
                s.moveBatch = 10
                s.moveGap = .seconds(1)
                return s
            }()
        }
    }

    /// Signs in with an app password you create, not in the browser.
    public var usesAppPassword: Bool { server.password }

    // Browser sign-in, for Gmail and Outlook only.
    // Thunderbird's public client IDs, as in the command-line tool. An installed
    // app's "secret" isn't one: PKCE protects the exchange.
    var clientID: String {
        self == .gmail
            ? "406964657835-aq8lmia8j95dhl1a2bvharmfk3t1hgqj.apps.googleusercontent.com"
            : "9e5f94bc-e8a4-4e73-b8be-63364c29d753"
    }
    var clientSecret: String? { self == .gmail ? "kSmqreRr0qwBWJgbf5Y-PjSU" : nil }
    var tokenURL: String {
        self == .gmail
            ? "https://oauth2.googleapis.com/token"
            : "https://login.microsoftonline.com/consumers/oauth2/v2.0/token"
    }
    var scope: String {
        self == .gmail
            ? "https://mail.google.com/"
            : "https://outlook.office.com/IMAP.AccessAsUser.All https://outlook.office.com/SMTP.Send offline_access"
    }
}

/// What the person has to do to finish an Outlook sign-in.
public struct DeviceCode: Sendable, Equatable {
    public var url: String
    public var code: String
}

/// Mail sign-ins, kept in the app's own keychain items.
public actor Accounts {
    struct Credentials: Codable {
        var provider: Provider
        var access_token: String  // or the app password
        var refresh_token: String?
        var expires_at: Date?
    }

    private struct Tokens: Decodable {
        var access_token: String?
        var refresh_token: String?
        var expires_in: Double?
        var error: String?
        var error_description: String?
    }

    static let legacyService = "inbox-reaper-oauth"
    static let legacyClaude = "inbox-reaper-anthropic"
    private var cache: [String: Credentials] = [:]

    public init() {}

    public static func isSignedIn(_ email: String) -> Bool {
        Keychain.exists(account: "oauth:\(email)") || Keychain.exists(service: legacyService, account: email)
    }

    /// A valid access token, refreshed when it expires within five minutes.
    public func token(for email: String) async throws -> String {
        var c = try credentials(email)
        if c.provider.usesAppPassword { return c.access_token }
        if let e = c.expires_at, e > Date().addingTimeInterval(300) { return c.access_token }
        guard let refresh = c.refresh_token else {
            throw IMAPError(message: "Sign in to \(email) again in Settings.", reconnect: false)
        }
        let t = try await post(c.provider, ["grant_type": "refresh_token", "refresh_token": refresh])
        guard let access = t.access_token else {
            throw IMAPError(
                message: "The sign-in for \(email) has expired. Sign in again in Settings. (\(t.error ?? "no token"))",
                reconnect: false)
        }
        c.access_token = access
        c.refresh_token = t.refresh_token ?? refresh
        c.expires_at = Date().addingTimeInterval(t.expires_in ?? 3600)
        try store(c, email)
        return access
    }

    private func credentials(_ email: String) throws -> Credentials {
        if let c = cache[email] { return c }
        if let d = try Keychain.read(account: "oauth:\(email)") {
            let c = try JSON.decoder.decode(Credentials.self, from: d)
            cache[email] = c
            return c
        }
        // First use: copy the command-line tool's sign-in. macOS asks you to allow it.
        guard let d = try Keychain.read(service: Self.legacyService, account: email) else {
            throw IMAPError(message: "Sign in to \(email) in Settings first.", reconnect: false)
        }
        let c = try JSON.decoder.decode(Credentials.self, from: d)
        try store(c, email)
        return c
    }

    private func store(_ c: Credentials, _ email: String) throws {
        cache[email] = c
        try Keychain.write(JSON.encoder().encode(c), account: "oauth:\(email)")
    }

    public func signOut(_ email: String) {
        cache[email] = nil
        Keychain.delete(account: "oauth:\(email)")
    }

    // MARK: Claude key

    public static var hasClaudeKey: Bool {
        Keychain.exists(account: "anthropic") || Keychain.exists(service: legacyClaude, account: "api-key")
    }

    public static func claudeKey() throws -> String? {
        if let d = try Keychain.read(account: "anthropic") { return String(decoding: d, as: UTF8.self) }
        guard let d = try Keychain.read(service: legacyClaude, account: "api-key") else { return nil }
        try Keychain.write(d, account: "anthropic")
        return String(decoding: d, as: UTF8.self)
    }

    public static func setClaudeKey(_ key: String) throws {
        try Keychain.write(Data(key.stripped.utf8), account: "anthropic")
    }

    // MARK: signing in

    /// Saves an app password once the mail server has accepted it.
    public func signIn(_ email: String, provider: Provider, appPassword: String) async throws {
        let password = try await Self.verified(email, appPassword, at: provider.server)
        try store(Credentials(provider: provider, access_token: password), email)
    }

    /// The password as the server takes it: AOL shows it in groups of four.
    static func verified(_ email: String, _ password: String, at server: MailServer) async throws -> String {
        let p = password.filter { !$0.isWhitespace }
        guard !p.isEmpty else { throw ReaperError("Enter the app password") }
        let c = IMAPConnection(server)
        defer { c.close() }
        try await c.open(user: email, secret: p)
        return p
    }

    public func signIn(
        _ email: String, provider: Provider, open: @escaping @Sendable (URL) -> Void,
        code: @escaping @Sendable (DeviceCode) -> Void
    ) async throws {
        guard !provider.usesAppPassword else { throw ReaperError("Enter an app password for \(email) in Settings") }
        let t =
            provider == .gmail
            ? try await redirectFlow(email, open: open) : try await deviceFlow(open: open, code: code)
        guard let access = t.access_token else {
            throw ReaperError("Sign-in failed: \(t.error_description ?? t.error ?? "no token")")
        }
        try store(
            Credentials(
                provider: provider, access_token: access, refresh_token: t.refresh_token,
                expires_at: Date().addingTimeInterval(t.expires_in ?? 3600)), email)
    }

    private func post(_ p: Provider, _ fields: [String: String], to url: String? = nil) async throws -> Tokens {
        var f = fields
        f["client_id"] = p.clientID
        if let s = p.clientSecret { f["client_secret"] = s }
        return try JSONDecoder().decode(Tokens.self, from: try await Self.form(url ?? p.tokenURL, f))
    }

    private static func form(_ url: String, _ fields: [String: String]) async throws -> Data {
        var r = URLRequest(url: URL(string: url)!)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "content-type")
        r.httpBody = Data(query(fields).utf8)
        return try await URLSession.shared.data(for: r).0
    }

    private static func query(_ f: [String: String]) -> String {
        let ok = CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))
        return f.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: ok)!)" }.joined(separator: "&")
    }

    private static func random() -> String {
        base64URL(Data((0..<48).map { _ in UInt8.random(in: 0...255) }))
    }
    private static func base64URL(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func redirectFlow(_ email: String, open: @Sendable (URL) -> Void) async throws -> Tokens {
        let redirect = "http://127.0.0.1:9004"
        let verifier = Self.random()
        let state = Self.random()
        let url =
            "https://accounts.google.com/o/oauth2/auth?"
            + Self.query([
                "response_type": "code", "client_id": Provider.gmail.clientID, "redirect_uri": redirect,
                "scope": Provider.gmail.scope, "state": state, "login_hint": email, "access_type": "offline",
                "prompt": "consent", "code_challenge_method": "S256",
                "code_challenge": Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))),
            ])
        let loopback = try Loopback(port: 9004)
        defer { loopback.stop() }
        open(URL(string: url)!)
        let query = try await loopback.wait()
        guard query["state"] == state else { throw ReaperError("Sign-in failed: unexpected reply") }
        guard let code = query["code"] else {
            throw ReaperError("Sign-in was refused: \(query["error"] ?? "no code")")
        }
        return try await post(
            .gmail,
            [
                "grant_type": "authorization_code", "code": code, "redirect_uri": redirect,
                "code_verifier": verifier,
            ])
    }

    private struct Device: Decodable {
        var device_code: String
        var user_code: String
        var verification_uri: String
        var interval: Double?
        var expires_in: Double?
    }

    private func deviceFlow(
        open: @Sendable (URL) -> Void, code: @Sendable (DeviceCode) -> Void
    ) async throws -> Tokens {
        let p = Provider.outlook
        let d = try JSONDecoder().decode(
            Device.self,
            from: try await Self.form(
                "https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode",
                ["client_id": p.clientID, "scope": p.scope]))
        code(DeviceCode(url: d.verification_uri, code: d.user_code))
        if let u = URL(string: d.verification_uri), u.scheme == "https" { open(u) }
        var interval = d.interval ?? 5
        let end = Date().addingTimeInterval(d.expires_in ?? 900)
        while Date() < end {
            try await Task.sleep(for: .seconds(interval))
            let t = try await post(
                p, ["grant_type": "urn:ietf:params:oauth:grant-type:device_code", "device_code": d.device_code])
            switch t.error {
            case "authorization_pending": continue
            case "slow_down": interval += 5
            default: return t
            }
        }
        throw ReaperError("The sign-in code expired. Try again.")
    }
}

/// Receives one OAuth redirect on 127.0.0.1.
private final class Loopback: @unchecked Sendable {
    private let listener: NWListener
    private let stream: AsyncThrowingStream<[String: String], Error>
    private let out: AsyncThrowingStream<[String: String], Error>.Continuation

    init(port: UInt16) throws {
        let p = NWParameters.tcp
        p.allowLocalEndpointReuse = true
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!)
        listener = try NWListener(using: p)
        (stream, out) = AsyncThrowingStream.makeStream()
        listener.stateUpdateHandler = { [out] state in
            if case .failed(let e) = state {
                out.finish(throwing: ReaperError("Couldn't listen for the sign-in reply: \(e.localizedDescription)"))
            }
        }
        listener.newConnectionHandler = { [out] c in
            c.start(queue: .global())
            c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                let line = String(decoding: data ?? Data(), as: UTF8.self).components(separatedBy: "\r\n")[0]
                let target = line.words.count > 1 ? line.words[1] : ""
                let items = URLComponents(string: "http://localhost" + target)?.queryItems ?? []
                let query = Dictionary(items.map { ($0.name, $0.value ?? "") }) { a, _ in a }
                let isReply = query["code"] != nil || query["error"] != nil
                let text = isReply ? "Done. You can close this window and go back to Inbox Reaper." : "Nothing here."
                let reply =
                    "HTTP/1.1 \(isReply ? 200 : 404) OK\r\nContent-Type: text/plain\r\nContent-Length: \(text.utf8.count)\r\nConnection: close\r\n\r\n\(text)"
                c.send(content: Data(reply.utf8), completion: .contentProcessed { _ in c.cancel() })
                if isReply {
                    out.yield(query)
                    out.finish()
                }
            }
        }
        listener.start(queue: .global())
    }

    func stop() { listener.cancel() }

    func wait() async throws -> [String: String] {
        for try await q in stream { return q }
        throw CancellationError()
    }
}
