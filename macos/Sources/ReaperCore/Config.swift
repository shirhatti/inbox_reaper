import Foundation

/// Which models read the emails nothing else could decide, in order.
public enum AIPlan: String, Codable, CaseIterable, Sendable, Identifiable {
    case claude  // Sonnet, then Opus for what Sonnet is unsure of
    case localThenClaude = "local_then_claude"
    case local
    case off

    public var id: String { rawValue }
    public var usesClaude: Bool { self == .claude || self == .localThenClaude }
    public var usesLocal: Bool { self == .local || self == .localThenClaude }

    public var title: String {
        switch self {
        case .claude: "Claude (Sonnet, then Opus)"
        case .localThenClaude: "This Mac, then Claude"
        case .local: "This Mac only"
        case .off: "Off"
        }
    }

    public var models: [String] {
        let claude = ["claude-sonnet-5-5", "claude-opus-5-5"]
        return switch self {
        case .claude: claude
        case .localThenClaude: [AIModel.local] + claude
        case .local: [AIModel.local]
        case .off: []
        }
    }
}

public enum AIModel {
    /// The on-device model's name in cascades and reports.
    public static let local = "local"
}

public struct Config: Codable, Sendable {
    public var email: String
    public var provider: Provider?  // set when the address alone does not tell
    public var plan: AIPlan = .claude
    public var localModel = "mlx-community/Llama-3.2-3B-Instruct-4bit"
    public var effort = "low"
    /// A model settles an email only at or above this confidence, unless it's the last.
    public var escalateBelow = 0.9
    /// The AI deletes only at or above this confidence.
    public var deleteConfidence = 0.7
    public var batchSize = 2000
    /// Scan the next page while you review the open one. Off until asked for: with
    /// Claude it spends money by itself.
    public var prefetch = false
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
    public var aiCache: URL { root.appending(path: "ai-cache.jsonl") }
    public var aiLabels: URL { root.appending(path: "ai-labels.jsonl") }
    public var history: URL { root.appending(path: "history.json") }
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
