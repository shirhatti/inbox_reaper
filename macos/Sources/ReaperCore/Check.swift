import Foundation

/// Compares this engine with the Python one (`macos/scripts/parity.py` writes
/// the input: each email with what Python computed for it).
public enum Check {
    struct Case: Decodable {
        var email: Email?
        var raw: String?  // base64, when parsing is checked too
        var now: Date
        var features: FeatureVector
        var signals: String
        var probability: Double
        var decision: String?  // of the deterministic steps and the combiner
        var key: String
    }

    public static func run(input: URL, account: String) throws {
        let folder = URL(filePath: account)
        let config = Config(email: folder.lastPathComponent)
        guard let combiner = try Combiner.load(folder.appending(path: "combiner.json")) else {
            throw ReaperError("no combiner in \(folder.path)")
        }
        let lines = try Data(contentsOf: input).split(separator: 0x0A)
        var wrong: [String: Int] = [:]
        func differ(_ what: String, _ uid: String, _ a: Any, _ b: Any) {
            wrong[what, default: 0] += 1
            if wrong[what]! <= 3 {
                print("\(what) differs for \(uid):\n  swift  \(String(reflecting: a).prefix(300))\n  python \(String(reflecting: b).prefix(300))")
            }
        }
        for line in lines {
            let c = try JSON.decoder.decode(Case.self, from: Data(line))
            guard let expected = c.email else { continue }
            var e = expected
            if let raw = c.raw.flatMap({ Data(base64Encoded: $0) }) {
                e = Email(uid: expected.uid, raw: raw)
                let u = e.uid
                if e.subject != expected.subject { differ("subject", u, e.subject, expected.subject) }
                if e.sender != expected.sender { differ("sender", u, e.sender, expected.sender) }
                if e.body != expected.body {
                    let p = e.body.commonPrefix(with: expected.body).count
                    differ("body", u, String(e.body.dropFirst(max(0, p - 30))), String(expected.body.dropFirst(max(0, p - 30))))
                }
                if abs(e.date.timeIntervalSince(expected.date)) > 1 { differ("date", u, e.date, expected.date) }
                if e.headers != expected.headers {
                    let k = Set(e.headers.keys).union(expected.headers.keys).first { e.headers[$0] != expected.headers[$0] }!
                    differ("header", u, "\(k): \(e.headers[k] ?? "-")", "\(k): \(expected.headers[k] ?? "-")")
                }
                if e.links != expected.links { differ("links", u, e.links.prefix(3), expected.links.prefix(3)) }
                if e.attachments != expected.attachments { differ("attachments", u, e.attachments, expected.attachments) }
                if e.unsubscribe != expected.unsubscribe {
                    differ("unsubscribe", u, e.unsubscribe as Any, expected.unsubscribe as Any)
                }
                if (e.imageCount, e.trackingPixels) != (expected.imageCount, expected.trackingPixels) {
                    differ("images", u, [e.imageCount, e.trackingPixels], [expected.imageCount, expected.trackingPixels])
                }
            }
            let f = Features.extract(e, FeatureContext(config: config, now: c.now))
            for k in Set(f.keys).union(c.features.keys) where abs((f[k] ?? -9) - (c.features[k] ?? -9)) > 1e-9 {
                differ("feature \(k)", e.uid, f[k] as Any, c.features[k] as Any)
            }
            if Features.describe(f) != c.signals { differ("signals", e.uid, Features.describe(f), c.signals) }
            let p = combiner.probability(f)
            if abs(p - c.probability) > 1e-9 { differ("probability", e.uid, p, c.probability) }
            let d = Filters.deterministic(e, config, rules: nil, heuristics: false, now: c.now)
                .map { "\($0.decision.rawValue):\($0.reason.rawValue)" }
                ?? combiner.decide(f).0.map { "\($0.rawValue):combiner" }
            if d != c.decision { differ("decision", e.uid, d ?? "AI", c.decision ?? "AI") }
            let key = VerdictCache.key(
                model: AIModel.claude, effort: "low",
                messages: Prompts.messages(e, signals: c.signals, owner: config.email, now: c.now))
            if key != c.key { differ("prompt", e.uid, key, c.key) }
        }
        print("\(lines.count) emails compared: " + (wrong.isEmpty ? "all identical" : "\(wrong.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))"))
    }
}

extension Check {
    /// Scores a local model against the account's hand labels, asking about
    /// every labelled email whatever the rules would have decided, alone and
    /// together with `Similarity`.
    ///
    /// `scores` keeps the model's answers, so a later run asks only about new
    /// labels. With `since`, only emails labelled from then on are tested, and
    /// similarity knows only the labels from before.
    public static func labels(
        account: String, model id: String, _ model: any LocalClassifier, scores: URL? = nil, since: Date? = nil
    ) async throws {
        let folder = URL(filePath: account)
        let files = AccountFiles(home: folder.deletingLastPathComponent(), email: folder.lastPathComponent)
        let config = Config(email: folder.lastPathComponent)
        var labels: [String: EmailLabel] = [:]
        for l in JSON.lines(EmailLabel.self, at: files.labels) { labels[l.uid] = l }
        let samples = JSON.lines(Sample.self, at: files.samples).filter { labels[$0.uid] != nil }
        func isNew(_ s: Sample) -> Bool { since.map { labels[s.uid]!.labeledAt >= $0 } ?? true }

        var answers: [String: Double] = [:]
        if let scores, let d = try? Data(contentsOf: scores) { answers = try JSON.decoder.decode([String: Double].self, from: d) }
        let started = Date()
        var asked = 0
        for s in samples where isNew(s) && answers[s.uid] == nil {
            let signals = Features.describe(
                Features.extract(s.email, FeatureContext(config: config, now: s.sampledAt)))
            let v = try await model.classify(
                Prompts.messages(s.email, signals: signals, owner: config.email, local: true, now: s.sampledAt), model: id)
            answers[s.uid] = v.delete == true ? v.confidence : 1 - v.confidence
            asked += 1
        }
        if asked > 0 {
            print("\(id): \(String(format: "%.2f", Date().timeIntervalSince(started) / Double(asked))) s per email")
            if let scores { try JSON.encoder().encode(answers).write(to: scores) }
        }

        let similarity = Similarity(since == nil ? samples : samples.filter { !isNew($0) }, labels)
        let tested = samples.filter(isNew)
        for (name, group) in [("all", tested), ("picked at random", tested.filter { $0.pickedBy != .cluster })] {
            if name != "all", group.count == tested.count { continue }
            func scored(_ p: (Sample) -> Double) -> [Scored] {
                group.map { Scored(p: p($0), wanted: labels[$0.uid]!.effective($0), email: $0.email) }
            }
            print("\n\(group.count) labelled emails (\(name))")
            report("model alone", scored { answers[$0.uid]! }, config)
            if let similarity {
                report("similarity alone", scored { similarity.deleteShare($0.email) }, config)
                report("both", scored { similarity.adjust(answers[$0.uid]!, for: $0.email) }, config)
            }
        }
    }

    private struct Scored {
        var p: Double
        var wanted: Decision
        var email: Email
    }

    private static func report(_ name: String, _ scored: [Scored], _ config: Config) {
        let deletes = scored.filter { $0.wanted == .delete }
        let keeps = scored.filter { $0.wanted == .keep }
        guard !deletes.isEmpty, !keeps.isEmpty else { return print("\(name): needs both keep and delete labels") }
        // Chance that a random delete scores above a random keep; 0.5 is guessing
        let ranked = deletes.reduce(0.0) { n, d in
            n + keeps.reduce(0.0) { $0 + (d.p > $1.p ? 1 : d.p == $1.p ? 0.5 : 0) }
        }
        print("\(name): ranking \(String(format: "%.3f", ranked / Double(deletes.count * keeps.count)))")
        func count(_ t: Double) -> String {
            "caught \(deletes.filter { $0.p >= t }.count) of \(deletes.count), wrong \(keeps.filter { $0.p >= t }.count) of \(keeps.count)"
        }
        print("  at the app's bar, \(config.deleteConfidence): \(count(config.deleteConfidence))")
        // Models differ in how sure they sound, so also compare at equal mistakes
        let bars = keeps.map(\.p).sorted(by: >)
        for wrong in [0, 2, 4, 6, 8, 12] where wrong < bars.count {
            let bar = bars[wrong].nextUp
            print("  \(wrong) mistakes allowed (above \(String(format: "%.2f", bar))): \(count(bar))")
        }
        print("  keeps it most wants to delete:")
        for k in keeps.sorted(by: { $0.p > $1.p }).prefix(6) {
            print("    \(String(format: "%.2f", k.p))  \(k.email.sender.prefix(40))  \(k.email.subject.prefix(60))")
        }
    }
}
