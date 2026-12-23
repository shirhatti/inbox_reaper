import Foundation

/// Emails as weighted word counts, so that a dot product says how alike two
/// are. On labelled mail this ranked better than embedding models did.
struct WordVectors: Sendable {
    typealias Vector = [Int: Double]
    private var ids: [String: Int] = [:]
    private var weights: [Double] = []

    private static let word = Rx("[a-z0]{2,}|0")
    private static let digits = Rx("[0-9]+")

    static func words(_ text: String) -> [String] {
        word.all(digits.replace(text.lowercased()) { _ in "0" })
    }

    /// Learns which words are common, and so say little, from `texts`.
    init(_ texts: [String]) {
        var seen: [String: Int] = [:]
        for t in texts { for w in Set(Self.words(t)) { seen[w, default: 0] += 1 } }
        for (w, n) in seen.sorted(by: { $0.key < $1.key }) where n >= 2 {
            ids[w] = weights.count
            weights.append(log(Double(texts.count + 1) / Double(n)))
        }
    }

    var dimensions: Int { weights.count }

    /// Unit length, or empty when no word is known.
    func vector(_ text: String) -> Vector {
        var v: Vector = [:]
        for w in Self.words(text) { if let i = ids[w] { v[i, default: 0] += 1 } }
        for (i, n) in v { v[i] = log1p(n) * weights[i] }
        let length = v.values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return length > 0 ? v.mapValues { $0 / length } : [:]
    }

    static func dot(_ a: Vector, _ b: Vector) -> Double {
        let (small, large) = a.count < b.count ? (a, b) : (b, a)
        return small.reduce(0) { $0 + $1.value * (large[$1.key] ?? 0) }
    }
}

/// How the labelled emails most like this one were decided.
struct Similarity: Sendable {
    static let neighbours = 15
    static let minExamples = 50

    private let words: WordVectors
    private let known: [(uid: String, vector: WordVectors.Vector, delete: Bool)]

    /// nil with too few labels to say anything.
    init?(_ labelled: [(email: Email, decision: Decision)]) {
        guard labelled.count >= Self.minExamples else { return nil }
        let words = WordVectors(labelled.map { Self.text($0.email) })
        self.words = words
        known = labelled.map { ($0.email.uid, words.vector(Self.text($0.email)), $0.decision == .delete) }
    }

    init?(_ samples: [Sample], _ labels: [String: EmailLabel]) {
        self.init(samples.compactMap { s in labels[s.uid].map { (s.email, $0.effective(s)) } })
    }

    private static func text(_ e: Email) -> String { "\(e.sender): \(e.subject)\n\(e.body.prefix(600))" }

    /// Share of the nearest labelled emails that were deletes, nearer ones
    /// counting more. The email's own label never counts.
    func deleteShare(_ e: Email) -> Double {
        let v = words.vector(Self.text(e))
        let near = known.lazy.filter { $0.uid != e.uid }
            .map { (likeness: WordVectors.dot(v, $0.vector), delete: $0.delete) }
            .sorted { $0.likeness > $1.likeness }.prefix(Self.neighbours)
        var (delete, all) = (0.0, 0.0)
        for n in near {
            let w = exp(8 * n.likeness)
            all += w
            if n.delete { delete += w }
        }
        return all > 0 ? delete / all : 0.5
    }

    /// The model's P(delete) moved by what similar emails suggest, compared
    /// with the usual share of deletes among the labels.
    func adjust(_ p: Double, for e: Email) -> Double {
        func logit(_ x: Double, _ edge: Double) -> Double {
            let x = min(max(x, edge), 1 - edge)
            return log(x / (1 - x))
        }
        let usual = Double(known.count { $0.delete }) / Double(known.count)
        return 1 / (1 + exp(-(logit(p, 1e-6) + logit(deleteShare(e), 0.02) - logit(usual, 0.02))))
    }

    func adjust(_ v: Verdict, for e: Email) -> Verdict {
        let p = adjust(v.wantsDelete ? v.confidence : 1 - v.confidence, for: e)
        return Verdict(delete: p >= 0.5, confidence: max(p, 1 - p))
    }
}

/// Chooses varied emails to label: groups them by wording and takes the most
/// typical one of each group. For the same number of labels the combiner
/// learned more from these than from random picks.
enum ClusterPicker {
    /// Up to `count` indices into `texts`; fewer when groups share a member.
    static func pick(_ count: Int, from texts: [String], using rng: inout SeededRandom) -> [Int] {
        guard count > 0 else { return [] }
        let words = WordVectors(texts)
        let vectors = texts.map(words.vector)
        let usable = vectors.indices.filter { !vectors[$0].isEmpty }
        guard usable.count > count else { return usable }

        func dense(_ v: WordVectors.Vector) -> [Double] {
            var d = [Double](repeating: 0, count: words.dimensions)
            for (i, x) in v { d[i] = x }
            return d
        }
        func dot(_ v: WordVectors.Vector, _ c: [Double]) -> Double { v.reduce(0) { $0 + $1.value * c[$1.key] } }
        var centres = usable.shuffled(using: &rng).prefix(count).map { dense(vectors[$0]) }
        for _ in 0..<8 {
            var sums = [[Double]](repeating: [Double](repeating: 0, count: words.dimensions), count: count)
            for i in usable {
                let nearest = centres.indices.max { dot(vectors[i], centres[$0]) < dot(vectors[i], centres[$1]) }!
                for (j, x) in vectors[i] { sums[nearest][j] += x }
            }
            for k in centres.indices {
                let length = sums[k].reduce(0) { $0 + $1 * $1 }.squareRoot()
                centres[k] = length > 0 ? sums[k].map { $0 / length } : dense(vectors[usable.randomElement(using: &rng)!])
            }
        }
        return Set(centres.map { c in usable.max { dot(vectors[$0], c) < dot(vectors[$1], c) }! }).sorted()
    }
}
