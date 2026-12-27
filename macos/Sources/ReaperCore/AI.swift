import CryptoKit
import Foundation

public struct ChatMessage: Sendable {
    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
    public var role: String
    public var content: String
}

/// One model's answer about one email.
public struct Verdict: Codable, Sendable {
    public var isMarketing: Bool
    public var confidence: Double
    public var delete: Bool?
    public var lifetime: Lifetime?
    public var category: String?

    enum CodingKeys: String, CodingKey {
        case confidence, delete, lifetime, category
        case isMarketing = "is_marketing"
    }

    public init(delete: Bool, confidence: Double) {
        isMarketing = delete
        self.delete = delete
        self.confidence = confidence
    }

    var wantsDelete: Bool { delete ?? isMarketing }
}

/// The on-device yes/no model. One email at a time.
public protocol LocalClassifier: Sendable {
    func classify(_ messages: [ChatMessage], model: String) async throws -> Verdict
    func unload() async
}

/// An error no later email can get past (a bad key, no credit, a model that won't load): stop the run.
public struct FatalAIError: LocalizedError {
    let message: String
    public init(message: String) { self.message = message }
    public var errorDescription: String? { message }
}

// MARK: prompts

/// These must match the Python tool byte for byte: cached answers are keyed by them.
enum Prompts {
    private static let ages: [(TimeInterval, String)] = [
        (3600, "less than an hour old"), (86400, "less than a day old"),
        (30 * 86400, "less than a month old"), (365 * 86400, "less than a year old"),
        (5 * 365 * 86400, "1-5 years old"),
    ]

    static func ageBand(_ e: Email, now: Date) -> String {
        let age = Expiry.age(e, now: now)
        return ages.first { age < $0.0 }?.1 ?? "over 5 years old"
    }

    private static let rules = """
        KEEP, whatever its age:
        - Records: receipts, order and payment confirmations, invoices, bank and card statements (including "your statement is ready"), tax forms and tax consents, contracts, leases, fee or charge changes, insurance, medical results and notices
        - Account notices with lasting consequences: data breach, account closed or expiring, "action required" or verification for an account the owner runs (a seller account, a phone number)
        - Mail written by a person to the owner, mail the owner sent (including from a work address), and work mail

        DELETE:
        - Marketing, promotions, sales, offers, newsletters, digests
        - Notifications and alerts whose moment has passed: balance and transaction alerts, "payment due" reminders, course and app notifications, social updates
        - Logistics once their date is past: check-in, pickup ready, out for delivery, appointment reminders, one-time codes, sign-in links
        - Surveys, feedback requests, "verify your account" or "log in to keep your account" nags

        When unsure whether something is a record worth keeping, keep it and give a low confidence.

        """

    /// The on-device model reads this much of the body, and the checks' summary
    /// of the whole email. On 300 labelled emails, with `AIModel.localBar`, 98%
    /// of its deletes were right; with the subject alone, no bar passed 97%.
    static let localBody = 200

    private static let ask =
        "Answer with the category, how long this kind of email stays useful (minutes, days or forever), whether it is marketing, whether to delete it today, and your confidence in that delete/keep decision."

    private static let yesNo =
        "Should this email be deleted today? Answer with one word, Yes to delete it or No to keep it."

    static func messages(
        _ e: Email, signals: String, owner: String, local: Bool = false, now: Date = Date()
    ) -> [ChatMessage] {
        let who = owner.isEmpty ? "" : " (\(owner))"
        let checks = signals.isEmpty ? "" : "Automated checks: \(signals)\n"
        let body = TextUtils.truncateSymmetric(e.body)
        return [
            ChatMessage(
                role: "system",
                content:
                    "You help someone clear out an old mailbox\(who). For each email, decide whether they would want to keep it today or delete it."
            ),
            ChatMessage(
                role: "user",
                content: rules
                    + "\nEmail (\(ageBand(e, now: now))):\nFrom: \(e.sender)\nSubject: \(e.subject)\nBody: \(local ? string(body.unicodeScalars.prefix(localBody)) : body)\n\n\(checks)"
                    + (local ? yesNo : ask)),
        ]
    }
}

// MARK: cache

/// Append-only file of answers, so no model is paid twice for one email.
public final class VerdictCache: @unchecked Sendable {
    private struct Row: Codable {
        var key: String
        var verdict: Verdict
        enum Key: String, CodingKey { case key }
        init(key: String, verdict: Verdict) {
            self.key = key
            self.verdict = verdict
        }
        init(from d: Decoder) throws {
            key = try d.container(keyedBy: Key.self).decode(String.self, forKey: .key)
            verdict = try Verdict(from: d)
        }
        func encode(to e: Encoder) throws {
            var c = e.container(keyedBy: Key.self)
            try c.encode(key, forKey: .key)
            try verdict.encode(to: e)
        }
    }

    private let url: URL
    private let lock = NSLock()
    private var entries: [String: Verdict] = [:]

    init(_ url: URL) {
        self.url = url
        for r in JSON.lines(Row.self, at: url) { entries[r.key] = r.verdict }
    }

    var count: Int { lock.withLock { entries.count } }
    func get(_ key: String) -> Verdict? { lock.withLock { entries[key] } }

    func put(_ key: String, _ v: Verdict) throws {
        try lock.withLock {
            guard entries[key] == nil else { return }
            entries[key] = v
            try JSON.append(Row(key: key, verdict: v), to: url)
        }
    }

    /// sha256 of Python's `json.dumps(..., sort_keys=True, ensure_ascii=False)`.
    static func key(model: String, effort: String?, messages: [ChatMessage]) -> String {
        let list = messages.map {
            "{\"content\": \(JSON.pythonString($0.content)), \"role\": \(JSON.pythonString($0.role))}"
        }
        let payload =
            "{\"effort\": \(effort.map(JSON.pythonString) ?? "null"), \"messages\": [\(list.joined(separator: ", "))], \"model\": \(JSON.pythonString(model))}"
        return SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: Claude

/// Minimal Messages API client: there is no official Swift SDK.
public actor ClaudeClient {
    private let key: String
    private let session: URLSession
    public private(set) var spent = 0.0  // US dollars, from reported token use

    public init(key: String) {
        self.key = key
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 120
        c.httpMaximumConnectionsPerHost = 16
        session = URLSession(configuration: c)
    }

    private static let schema: [String: Any] = [
        "type": "object", "title": "KeepOrDeleteResponse",
        "description": "What Claude fills in for the keep-or-delete question.",
        "additionalProperties": false,
        "required": ["category", "lifetime", "is_marketing", "delete", "confidence"],
        "properties": [
            "category": [
                "title": "Category",
                "enum": [
                    "record", "personal", "work", "account_security", "notification", "logistics",
                    "marketing", "survey", "other",
                ],
            ],
            "lifetime": [
                "title": "Lifetime", "enum": ["minutes", "days", "forever"],
                "description": "How long this kind of email stays useful after it arrives",
            ],
            "is_marketing": ["title": "Is Marketing", "type": "boolean"],
            "delete": [
                "title": "Delete", "type": "boolean", "description": "Whether the owner would delete it today",
            ],
            "confidence": [
                "title": "Confidence", "type": "number",
                "description": "Confidence in delete\n\n{maximum: 1.0, minimum: 0.0}",
            ],
        ],
    ]

    private struct Reply: Decodable {
        struct Block: Decodable {
            var type: String
            var text: String?
        }
        struct Usage: Decodable {
            var input_tokens: Int
            var output_tokens: Int
        }
        var content: [Block]
        var stop_reason: String?
        var usage: Usage
    }

    private struct Failure: Decodable {
        struct Detail: Decodable { var message: String }
        var error: Detail
    }

    /// nil when Claude refuses or its answer is cut short.
    func classify(_ messages: [ChatMessage], model: String, effort: String) async throws -> Verdict? {
        let body: [String: Any] = [
            "model": model, "max_tokens": 4000,
            "system": messages.filter { $0.role == "system" }.map(\.content).joined(separator: "\n\n"),
            "messages": messages.filter { $0.role != "system" }.map { ["role": $0.role, "content": $0.content] },
            "output_config": ["effort": effort, "format": ["type": "json_schema", "schema": Self.schema]],
        ]
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")

        let data = try await send(request)
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        // Sonnet: $2 in, $10 out per million tokens
        spent += (Double(reply.usage.input_tokens) * 2 + Double(reply.usage.output_tokens) * 10) / 1e6
        guard reply.stop_reason == "end_turn",
            let text = reply.content.last(where: { $0.type == "text" })?.text
        else { return nil }
        let v = try JSON.decoder.decode(Verdict.self, from: Data(text.utf8))
        guard v.delete != nil, (0...1).contains(v.confidence) else { return nil }
        return v
    }

    private func send(_ request: URLRequest) async throws -> Data {
        var attempt = 0
        while true {
            attempt += 1
            var wait = min(30, 0.5 * pow(2, Double(attempt))) * Double.random(in: 0.75...1.25)
            do {
                let (data, response) = try await session.data(for: request)
                let http = response as! HTTPURLResponse
                if http.statusCode == 200 { return data }
                let message =
                    (try? JSONDecoder().decode(Failure.self, from: data))?.error.message
                    ?? "HTTP \(http.statusCode)"
                if [401, 403, 404].contains(http.statusCode) || message.contains("credit balance") {
                    throw FatalAIError(message: "Claude: \(message)")
                }
                guard [408, 409, 429].contains(http.statusCode) || http.statusCode >= 500, attempt < 6 else {
                    throw ReaperError("Claude: \(message)")
                }
                if let s = http.value(forHTTPHeaderField: "retry-after").flatMap(Double.init) {
                    wait = min(max(s, wait), 60)
                }
            } catch let e as URLError where e.code != .cancelled && attempt < 6 {
                // dropped connection or timeout: try again
            }
            try await Task.sleep(for: .seconds(wait))
        }
    }
}

// MARK: decider

/// Asks the plan's model about one email. Any failure keeps the email.
final class AIDecider: Sendable {
    let config: Config
    let model: String
    let cache: VerdictCache?
    let claude: ClaudeClient?
    let local: LocalClassifier?
    let similarity: Similarity?  // moves the on-device model's answers only

    /// nil when the AI is off.
    init?(
        config: Config, cache: VerdictCache?, claude: ClaudeClient?, local: LocalClassifier?,
        similarity: Similarity? = nil
    ) {
        guard let model = config.plan.model else { return nil }
        self.config = config
        self.model = model
        self.cache = cache
        self.claude = claude
        self.local = local
        self.similarity = model == AIModel.local ? similarity : nil
    }

    func decide(_ e: Email, signals: String) async throws -> EmailDecision {
        var verdict: Verdict?
        do {
            verdict = try await ask(e, signals)
        } catch let error where error is FatalAIError || error is CancellationError {
            throw error
        } catch {
            try Task.checkCancellation()
        }
        if let similarity, let v = verdict { verdict = similarity.adjust(v, for: e) }
        return Self.decision(verdict, config, model)
    }

    static func decision(_ v: Verdict?, _ c: Config, _ model: String) -> EmailDecision {
        let bar = model == AIModel.local ? max(c.deleteConfidence, AIModel.localBar) : c.deleteConfidence
        let delete = v.map { $0.wantsDelete && $0.confidence >= bar } ?? false
        return EmailDecision(
            decision: delete ? .delete : .keep, reason: .aiClassified, confidence: v?.confidence ?? 0,
            aiModel: model)
    }

    private func ask(_ e: Email, _ signals: String) async throws -> Verdict? {
        let isLocal = model == AIModel.local
        let messages = Prompts.messages(e, signals: signals, owner: config.email, local: isLocal)
        let key = VerdictCache.key(
            model: isLocal ? "mlx-swift:\(config.localModel)" : model,
            effort: isLocal ? nil : config.effort, messages: messages)
        if let hit = cache?.get(key) { return hit }
        let answer: Verdict?
        if isLocal {
            guard let local else { throw FatalAIError(message: "The on-device model isn't available") }
            answer = try await local.classify(messages, model: config.localModel)
        } else {
            guard let claude else { throw FatalAIError(message: "Add your Claude API key in Settings first") }
            answer = try await claude.classify(messages, model: model, effort: config.effort)
        }
        if let answer { try cache?.put(key, answer) }
        return answer
    }
}

// MARK: answers as training data

struct AILabel: Codable {
    var uid: String
    var label: Decision
    var confidence: Double
    var model: String?
    var question: String?
    var recorded_at: String?
    var features: FeatureVector
    var sender: String?
    /// How many emails like it this one stands for: more for the audited ones.
    var weight: Double?
    /// The fast path may never delete one like this.
    var vetoed: Bool?

    static let question = "keep_or_delete"

    /// Changes with what the on-device model reads and its bar, so the fast
    /// path never learns from answers it would no longer give.
    static func question(for model: String?) -> String {
        model == AIModel.local ? "\(question)_\(Prompts.localBody)_\(AIModel.localBar)" : question
    }

    /// Claude's answers only: the on-device model's confidence is scaled to fit
    /// its own delete bar, so 90% doesn't mean the same thing.
    static func latest(_ url: URL, model: String) -> [AILabel] {
        var seen: Set<String> = []
        return JSON.lines(AILabel.self, at: url).reversed()
            .filter { $0.model == model && $0.question == question(for: model) && seen.insert($0.uid).inserted }.reversed()
    }

    static func examples(_ url: URL, excluding: Set<String>) -> [TrainingExample] {
        var latest: [String: AILabel] = [:]
        for row in JSON.lines(AILabel.self, at: url) where row.model != AIModel.local { latest[row.uid] = row }
        return latest.values
            .filter { $0.question == question && $0.confidence >= 0.9 && !excluding.contains($0.uid) }
            .sorted { $0.uid < $1.uid }
            .map { TrainingExample(features: $0.features, label: $0.label, weight: 0.25, strict: false) }
    }
}
