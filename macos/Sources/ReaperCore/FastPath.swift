import Foundation

/// Decides what the AI would almost surely answer, without asking it. Learned
/// from the AI's own answers in this account and kept in its folder: people's
/// mail differs too much to share one.
struct FastPath: Codable, Sendable {
    var scorer: Combiner

    /// Answers needed before it's trusted at all.
    static let enough = 1000
    static let most = 20_000
    /// How often it must agree with the AI on senders it never saw. A wrong
    /// keep only leaves an email where it was.
    static let deletesAgree = 0.98
    static let keepsAgree = 0.95
    /// The AI still answers one in this many of the emails it could decide, to
    /// keep it honest and its training data like the whole mailbox.
    static let audit = 10

    private static let notice = Rx(
        #"notice|breach|incident|important|verif(y|ication)|\bready\b|benefits|account|terms|privacy|policy|legal|lawsuit|settlement|correction|private message|security|consent|statement|clos(ing|ure)|deactivat|action (required|item)"#,
        ignoreCase: true)
    private static let human = ["sender.person", "sender.freemail", "header.reply_thread", "header.subject_reply"]

    /// Mail a person may have written, and notices: never deleted without the AI.
    static func needsAI(subject: String, _ f: FeatureVector) -> Bool {
        human.contains { (f[$0] ?? 0) != 0 } || notice.matches(subject)
    }

    static func isAudited(_ uid: String) -> Bool { (Int(uid) ?? 0) % audit == 0 }

    func decide(_ e: Email, _ f: FeatureVector) -> EmailDecision? {
        let p = scorer.probability(f)
        if p >= scorer.deleteThreshold, !Self.needsAI(subject: e.subject, f) {
            return EmailDecision(decision: .delete, reason: .fastPath, confidence: p)
        }
        return p <= scorer.keepThreshold ? EmailDecision(decision: .keep, reason: .fastPath, confidence: 1 - p) : nil
    }

    static func load(_ url: URL) -> FastPath? {
        (try? Combiner.load(url)).flatMap { $0 }.map(FastPath.init)
    }

    /// nil while there's too little to learn from, or it doesn't agree enough.
    static func train(_ answers: [AILabel]) -> FastPath? {
        let rows = answers.suffix(most)
        guard rows.count >= enough, Set(rows.map(\.label)).count == 2 else { return nil }
        // The date says when it was scanned as much as what it is
        let names = Set(rows.flatMap(\.features.keys)).filter { !$0.hasPrefix("history.") && $0 != "time.log_age_days" }.sorted()
        let d = Combiner.Matrix(
            x: rows.flatMap { r in names.map { r.features[$0] ?? 0 } }, y: rows.map { $0.label == .delete ? 1 : 0 },
            w: rows.map { $0.weight ?? 1 }, strict: rows.map { _ in false }, cols: names.count)
        // Whole senders are held out: knowing a sender's other emails would flatter it
        let fold = rows.map { r in (r.sender ?? r.uid).utf8.reduce(5381) { ($0 &* 33) &+ Int($1) } & 0xffff }.map { $0 % 5 }
        var p = [Double](repeating: 0.5, count: d.rows)
        for f in 0..<5 {
            let test = fold.indices.filter { fold[$0] == f }
            let part = d.subset(fold.indices.filter { fold[$0] != f })
            guard !test.isEmpty, Set(part.y).count == 2 else { continue }
            for (i, q) in zip(test, Combiner.predict(Combiner.fit(part, l2: 1, steps: 500), d.subset(test))) { p[i] = q }
        }
        let vetoed = rows.map { $0.vetoed == true }
        let order = p.indices.sorted { p[$0] > p[$1] }
        let delete = threshold(order.filter { !vetoed[$0] }, p, d, wanted: 1, agree: deletesAgree)
        let keep = threshold(order.reversed(), p, d, wanted: 0, agree: keepsAgree)
        guard delete != nil || keep != nil else { return nil }
        func share(_ on: (Int) -> Bool) -> Double {
            p.indices.filter(on).reduce(0) { $0 + d.w[$1] } / d.w.reduce(0, +)
        }
        let (hi, lo) = (delete ?? 2, keep ?? -1)
        let all = Combiner.fit(d, l2: 1, steps: 500)
        return FastPath(
            scorer: Combiner(
                featureNames: names, mean: all.mean, scale: all.scale, weights: all.coef, bias: all.bias,
                deleteThreshold: hi, keepThreshold: min(lo, hi - 1e-6), trainedOn: rows.count,
                generatedAt: Stamp.format(Date(), zone: "+00:00"),
                metrics: ["deletes": share { p[$0] >= hi && !vetoed[$0] }, "keeps": share { p[$0] <= lo }]))
    }

    /// How far down `order`, surest first, it still agrees with the AI often enough.
    private static func threshold(_ order: [Int], _ p: [Double], _ d: Combiner.Matrix, wanted: Double, agree: Double) -> Double? {
        var best: Double?
        var (right, total) = (0.0, 0.0)
        for (n, i) in order.enumerated() {
            total += d.w[i]
            if d.y[i] == wanted { right += d.w[i] }
            let lastOfValue = n + 1 == order.count || p[order[n + 1]] != p[i]
            if lastOfValue, n >= 49, right / total >= agree { best = p[i] }
        }
        return best
    }
}
