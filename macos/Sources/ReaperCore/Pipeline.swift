import Foundation

/// One decision, as stored in a batch's report.
public struct ReportRow: Codable, Sendable, Identifiable, Equatable {
    public var uid: String
    public var operation: String
    public var reason: String?
    public var aiModel: String?
    public var date: Date
    public var sender: String
    public var subject: String
    public var unsubscribe: Unsubscribe?

    public var id: String { uid }
    public var isDelete: Bool { operation == "delete" }

    enum CodingKeys: String, CodingKey {
        case uid, operation, reason, date, sender, subject, unsubscribe
        case aiModel = "ai_model"
    }
}

public struct RunProgress: Sendable, Equatable {
    public var processed = 0
    public var total = 0
    public var deletes = 0
    public var rate = 0.0  // emails per second
    public var cost = 0.0  // US dollars
}

/// Decides emails: hard keeps, expiry, rules, the combiner or fast path, then the AI.
struct Pipeline: Sendable {
    let config: Config
    let rules: RuleSet?
    let combiner: Combiner?
    let ai: AIDecider?
    let aiLabels: URL?
    let fast: FastPath?  // only without a combiner
    private let labelLock = NSLock()

    init(config: Config, rules: RuleSet?, combiner: Combiner?, ai: AIDecider?, aiLabels: URL?, fast: FastPath? = nil) throws {
        if combiner?.needsHistory == true {
            throw ReaperError("combiner.json was trained with mailbox history, which this app doesn't use. Remove it from the account's folder.")
        }
        self.config = config
        self.rules = rules
        self.combiner = combiner
        self.ai = ai
        self.aiLabels = aiLabels
        self.fast = combiner == nil ? fast : nil
    }

    func classify(_ e: Email, now: Date = Date()) async throws -> EmailDecision {
        if let d = Filters.deterministic(e, config, rules: rules, heuristics: combiner == nil, now: now) {
            return d
        }
        // The AI gets these as hints, combiner or not
        let features = Features.extract(e, FeatureContext(config: config, rules: rules, now: now))
        if let combiner {
            let (verdict, p) = combiner.decide(features)
            if let verdict {
                return EmailDecision(
                    decision: verdict, reason: .combiner, confidence: verdict == .delete ? p : 1 - p)
            }
        }
        guard let ai else { return EmailDecision(decision: .keep, reason: .undecided) }
        let quick = fast?.decide(e, features)
        if let quick, !FastPath.isAudited(e.uid) { return quick }
        let d = try await ai.decide(e, signals: Features.describe(features))
        if let aiLabels, d.reason == .aiClassified, d.confidence > 0 {
            let row = AILabel(
                uid: e.uid, label: d.decision, confidence: d.confidence, model: d.aiModel,
                question: AILabel.question(for: d.aiModel), recorded_at: Stamp.format(Date(), zone: "+00:00"), features: features,
                sender: Filters.senderDomain(e.sender), weight: quick == nil ? nil : Double(FastPath.audit),
                vetoed: FastPath.needsAI(subject: e.subject, features) ? true : nil)
            labelLock.withLock { try? JSON.append(row, to: aiLabels) }  // a by-product: never stops a run
        }
        return d
    }

    /// Fetches and decides `uids`, calling `each` with every decision in turn.
    func run(
        _ uids: [String], in mailbox: Mailbox, each: @escaping (ReportRow) async throws -> Void
    ) async throws {
        let batches = stride(from: 0, to: uids.count, by: Mailbox.fetchBatch).map {
            Array(uids[$0..<min($0 + Mailbox.fetchBatch, uids.count)])
        }
        guard !batches.isEmpty else { return }
        func fetch(_ i: Int) -> Task<[String: Mailbox.Message], Error>? {
            i < batches.count ? Task { try await mailbox.messages(batches[i]) } : nil
        }
        var next = fetch(0)
        defer { next?.cancel() }
        // Two AI batches' worth, so quick decisions never wait behind the model
        let limit = 2 * max(1, config.aiBatch)
        try await withThrowingTaskGroup(of: ReportRow.self) { group in
            var running = 0
            for i in batches.indices {
                let messages = try await next!.value
                next = fetch(i + 1)
                for uid in batches[i] {
                    guard let message = messages[uid] else { continue }
                    if running >= limit, let row = try await group.next() {
                        running -= 1
                        try await each(row)
                    }
                    running += 1
                    group.addTask { try await row(uid, message) }
                }
            }
            for try await row in group { try await each(row) }
        }
    }

    private func row(_ uid: String, _ m: Mailbox.Message) async throws -> ReportRow {
        let e = Email(uid: uid, raw: m.raw, arrived: m.arrived)
        var r = ReportRow(
            uid: uid, operation: "keep", date: e.date, sender: e.sender, subject: e.subject,
            unsubscribe: e.unsubscribe)
        do {
            let d = try await classify(e)
            r.operation = d.decision.rawValue
            r.reason = d.reason.rawValue
            r.aiModel = d.aiModel
        } catch let error where error is FatalAIError || error is CancellationError {
            throw error
        } catch {
            r.reason = "error: \(error.localizedDescription)"  // any other failure keeps the email
        }
        return r
    }
}
