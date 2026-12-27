import Foundation

/// The model that reads the emails nothing else could decide.
public enum AIPlan: String, Codable, CaseIterable, Sendable, Identifiable {
    case local
    case claude
    case off

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .local: "This Mac (free, private)"
        case .claude: "Claude Sonnet (paid)"
        case .off: "Off"
        }
    }

    public var model: String? {
        switch self {
        case .local: AIModel.local
        case .claude: AIModel.claude
        case .off: nil
        }
    }
}

public enum AIModel {
    /// The on-device model's name in reports.
    public static let local = "local"
    public static let claude = "claude-sonnet-5-5"
    /// How sure the on-device model must be to suggest a delete: a wrong one
    /// costs far more than one missed.
    static let localBar = 0.9
}

public struct Config: Codable, Sendable {
    public var email: String
    public var provider: Provider?  // set when the address alone does not tell
    public var plan: AIPlan = .local
    public var localModel = "mlx-community/Qwen3.5-4B-MLX-4bit"
    public var effort = "low"
    /// The AI deletes only at or above this confidence.
    public var deleteConfidence = 0.7
    /// Lets similar labelled emails move the on-device model's answer. Off until
    /// `reaper-check labels` shows it helps on labels it wasn't designed on.
    /// Optional so that settings saved before it existed still load.
    public var similarity: Bool?
    /// Emails per scan with Claude, which only scans when asked: it costs money.
    public var batchSize = 2000
    /// You paused background scanning. Optional, as above.
    public var paused: Bool?
    /// Unsubscribes from senders you delete unless false. Optional, as above.
    public var autoUnsubscribe: Bool?
    /// Moves emails that your decisions cover to Trash as they arrive. Optional, as above.
    public var autoDelete: Bool?
    /// You let the app send unsubscribe emails without asking. Optional, as above.
    public var sendsWithoutAsking: Bool?
    public var keywords: [String] = []
    public var whitelist: [String] = []
    public var importantExtensions = [".pdf", ".doc", ".docx"]
    public var aiBatch = 8

    public init(email: String) { self.email = email }
}

/// Files for one account, shared with the command-line tool.
public struct AccountFiles: Sendable {
    public let root: URL
    public init(home: URL, email: String) { root = home.appending(path: email) }

    public static var home: URL {
        if let p = ProcessInfo.processInfo.environment["INBOX_REAPER_HOME"] {
            return URL(filePath: p, directoryHint: .isDirectory)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".inbox-reaper")
    }

    public static func accounts(in home: URL = AccountFiles.home) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? [])
            .filter { $0.contains("@") }.sorted()
    }

    public var review: URL { root.appending(path: "review") }
    public var state: URL { review.appending(path: "state.json") }
    public var samples: URL { root.appending(path: "training/samples.jsonl") }
    public var labels: URL { root.appending(path: "training/labels.jsonl") }
    public var combiner: URL { root.appending(path: "combiner.json") }
    public var fastPath: URL { root.appending(path: "fast-path.json") }
    public var aiCache: URL { root.appending(path: "ai-cache.jsonl") }
    public var aiLabels: URL { root.appending(path: "ai-labels.jsonl") }
    public var history: URL { root.appending(path: "history.json") }
    public var senders: URL { root.appending(path: "senders.json") }
    public var unsubscribed: URL { root.appending(path: "unsubscribed.jsonl") }
    public var rules: URL { root.appending(path: "rules.json") }
    public var appConfig: URL { root.appending(path: "mac-app.json") }

    public func batch(_ id: Int) -> URL { review.appending(path: String(format: "batch-%04d", id)) }

    public func loadConfig(email: String) -> Config {
        guard let d = try? Data(contentsOf: appConfig), let c = try? JSON.decoder.decode(Config.self, from: d)
        else { return Config(email: email) }
        return c
    }

    public func save(_ config: Config) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSON.encoder(pretty: true).encode(config).write(to: appConfig, options: .atomic)
    }
}
