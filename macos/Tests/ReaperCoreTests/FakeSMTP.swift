import Foundation
import Network

@testable import ReaperCore

/// A mail server on 127.0.0.1 that keeps what it's sent.
final class FakeSMTP: @unchecked Sendable {
    let lock = NSLock()
    private var got: [String] = []
    var refuse: String?  // answers this command with an error
    private let listener: NWListener
    private(set) var port = 0
    var lines: [String] { lock.withLock { got } }

    init() async throws {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: p)
        listener.newConnectionHandler = { [weak self] c in
            c.start(queue: .global())
            self?.say(c, "220 ready")
            self?.read(c, Data(), body: false)
        }
        port = await withCheckedContinuation { k in
            listener.stateUpdateHandler = { [listener] s in
                guard case .ready = s else { return }
                listener.stateUpdateHandler = nil
                k.resume(returning: Int(listener.port!.rawValue))
            }
            listener.start(queue: .global())
        }
    }

    private func say(_ c: NWConnection, _ s: String) {
        c.send(content: Data((s + "\r\n").utf8), completion: .contentProcessed { _ in })
    }

    private func read(_ c: NWConnection, _ have: Data, body: Bool) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] d, _, _, _ in
            guard let self, let d else { return }
            var (buffer, body) = (have + d, body)
            while let r = buffer.range(of: Data("\r\n".utf8)) {
                let line = String(decoding: buffer[buffer.startIndex..<r.lowerBound], as: UTF8.self)
                buffer = Data(buffer[r.upperBound...])
                lock.withLock { self.got.append(line) }
                if body {
                    if line == "." {
                        body = false
                        say(c, "250 queued")
                    }
                } else if let refuse, line.hasPrefix(refuse) {
                    say(c, refuse == "AUTH" ? "334 eyJ9" : "550-No such\r\n550 mailbox")
                } else if line.isEmpty {
                    say(c, "535 bad sign-in")
                } else {
                    body = line == "DATA"
                    say(c, body ? "354 go on" : line.hasPrefix("AUTH") ? "235 ok" : line.hasPrefix("EHLO") ? "250-fake\r\n250 AUTH XOAUTH2" : "250 ok")
                }
            }
            read(c, buffer, body: body)
        }
    }
}
