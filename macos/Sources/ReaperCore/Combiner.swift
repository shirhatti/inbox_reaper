import Accelerate
import Foundation

struct TrainingExample {
    var features: FeatureVector
    var label: Decision
    var weight = 1.0
    /// A hand label: the delete threshold always sits above every held-out strict keep.
    var strict = true
}

/// Logistic regression over the features. It decides only when confident and
/// leaves the rest to the AI.
public struct Combiner: Codable, Sendable {
    public var version = 1
    public var featureNames: [String]
    public var mean: [Double]
    public var scale: [Double]
    public var weights: [Double]
    public var bias: Double
    public var deleteThreshold: Double
    public var keepThreshold: Double
    public var trainedOn: Int
    public var generatedAt: String?
    public var metrics: [String: Double] = [:]

    enum CodingKeys: String, CodingKey {
        case version, mean, scale, weights, bias, metrics
        case featureNames = "feature_names"
        case deleteThreshold = "delete_threshold"
        case keepThreshold = "keep_threshold"
        case trainedOn = "trained_on"
        case generatedAt = "generated_at"
    }

    static func load(_ url: URL) throws -> Combiner? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let c = try JSON.decoder.decode(Combiner.self, from: Data(contentsOf: url))
        guard c.version == 1 else { throw ReaperError("combiner version \(c.version) isn't supported") }
        return c
    }

    func save(_ url: URL) throws { try JSON.encoder(pretty: true).encode(self).write(to: url, options: .atomic) }

    var needsHistory: Bool {
        featureNames.firstIndex(of: "history.available").map { mean[$0] > 0 } ?? false
    }

    func probability(_ f: FeatureVector) -> Double {
        var z = bias
        for (i, name) in featureNames.enumerated() {
            z += ((f[name] ?? 0) - mean[i]) / scale[i] * weights[i]
        }
        return Self.sigmoid(z)
    }

    func decide(_ f: FeatureVector) -> (Decision?, Double) {
        let p = probability(f)
        if p >= deleteThreshold {
            // A person may have written it: the AI reads it first
            return ((f["sender.person"] ?? 0) != 0 ? nil : .delete, p)
        }
        return (p <= keepThreshold ? .keep : nil, p)
    }

    static func sigmoid(_ z: Double) -> Double { 1 / (1 + exp(-min(30, max(-30, z)))) }

    // MARK: training

    struct Matrix {
        var x: [Double]  // row-major
        var y: [Double]
        var w: [Double]
        var strict: [Bool]
        let cols: Int
        var rows: Int { y.count }

        func subset(_ idx: [Int]) -> Matrix {
            var d = Matrix(x: [], y: [], w: [], strict: [], cols: cols)
            d.x.reserveCapacity(idx.count * cols)
            for i in idx {
                d.x += x[(i * cols)..<((i + 1) * cols)]
                d.y.append(y[i])
                d.w.append(w[i])
                d.strict.append(strict[i])
            }
            return d
        }
    }

    struct Params {
        var mean: [Double], scale: [Double], coef: [Double]
        var bias: Double
    }

    static func fit(_ d: Matrix, l2: Double, steps: Int = 2000) -> Params {
        let (n, m) = (d.rows, d.cols)
        var mean = [Double](repeating: 0, count: m)
        var scale = mean
        for j in 0..<m {
            for i in 0..<n { mean[j] += d.x[i * m + j] }
            mean[j] /= Double(n)
            for i in 0..<n { scale[j] += pow(d.x[i * m + j] - mean[j], 2) }
            scale[j] = sqrt(scale[j] / Double(n))
            if scale[j] < 1e-9 { scale[j] = 1 }
        }
        var z = d.x
        for i in 0..<n { for j in 0..<m { z[i * m + j] = (z[i * m + j] - mean[j]) / scale[j] } }
        var coef = [Double](repeating: 0, count: m)
        var bias = 0.0
        let total = d.w.reduce(0, +)
        var score = [Double](repeating: 0, count: n)
        var grad = [Double](repeating: 0, count: m)
        for _ in 0..<steps {
            vDSP_mmulD(z, 1, coef, 1, &score, 1, vDSP_Length(n), 1, vDSP_Length(m))
            var sum = 0.0
            for i in 0..<n {
                score[i] = (sigmoid(score[i] + bias) - d.y[i]) * d.w[i]
                sum += score[i]
            }
            vDSP_mmulD(score, 1, z, 1, &grad, 1, 1, vDSP_Length(m), vDSP_Length(n))
            for j in 0..<m { coef[j] -= 0.5 * (grad[j] / total + l2 * coef[j] / total) }
            bias -= 0.5 * sum / total
        }
        return Params(mean: mean, scale: scale, coef: coef, bias: bias)
    }

    static func predict(_ p: Params, _ d: Matrix) -> [Double] {
        (0..<d.rows).map { i in
            var z = p.bias
            for j in 0..<d.cols { z += (d.x[i * d.cols + j] - p.mean[j]) / p.scale[j] * p.coef[j] }
            return sigmoid(z)
        }
    }

    /// (keep, delete) thresholds for held-out probabilities `p`.
    static func thresholds(
        _ p: [Double], _ d: Matrix, maxMissed: Double, maxFalseDelete: Double
    ) -> (Double, Double) {
        let keeps = p.indices.filter { d.y[$0] == 0 }.sorted { p[$0] > p[$1] }
        let budget = maxFalseDelete * keeps.reduce(0) { $0 + d.w[$1] }
        var delete = 0.0
        var above = 0.0
        for i in keeps {
            above += d.w[i]
            if above > budget {
                delete = min(1, p[i] + 1e-6)
                break
            }
        }
        if let top = keeps.first(where: { d.strict[$0] }) { delete = max(delete, min(1, p[top] + 1e-6)) }
        var keep = 0.0
        var missed = 0.0
        var weight = 0.0
        let order = p.indices.sorted { p[$0] < p[$1] }
        for (n, i) in order.enumerated() {
            missed += d.w[i] * d.y[i]
            weight += d.w[i]
            let lastOfValue = n + 1 == order.count || p[order[n + 1]] > p[i]
            if lastOfValue, missed / weight <= maxMissed { keep = p[i] }
        }
        return (min(keep, delete - 1e-6), delete)
    }

    private static func folds(_ n: Int, _ k: Int, _ rng: inout SeededRandom) -> [([Int], [Int])] {
        let order = Array(0..<n).shuffled(using: &rng)
        return (0..<k).map { f in
            let test = stride(from: f, to: n, by: k).map { order[$0] }
            let held = Set(test)
            return ((0..<n).filter { !held.contains($0) }, test)
        }
    }

    static func train(
        _ examples: [TrainingExample], l2: Double = 1, folds k: Int = 5, maxMissed: Double = 0.1,
        maxFalseDelete: Double = 0, seed: UInt64 = 0
    ) throws -> Combiner {
        guard Set(examples.map(\.label)).isSuperset(of: [.keep, .delete]) else {
            throw ReaperError("training needs both keep and delete examples")
        }
        let names = Set(examples.flatMap(\.features.keys)).sorted()
        let d = Matrix(
            x: examples.flatMap { e in names.map { e.features[$0] ?? 0 } },
            y: examples.map { $0.label == .delete ? 1 : 0 }, w: examples.map(\.weight),
            strict: examples.map(\.strict), cols: names.count)
        let n = d.rows
        var rng = SeededRandom(seed: seed)
        var heldOut = [Double](repeating: 0, count: n)
        var decidedDelete = [Bool](repeating: false, count: n)
        var decidedKeep = decidedDelete
        for (tr, test) in folds(n, max(2, min(k, n)), &rng) {
            let part = d.subset(tr)
            guard Set(part.y).count == 2 else { continue }
            let p = predict(fit(part, l2: l2), d.subset(test))
            for (i, t) in test.enumerated() { heldOut[t] = p[i] }
            // Nested: this fold's thresholds come from its own training part only
            var inner = [Double](repeating: 0, count: tr.count)
            for (a, b) in folds(tr.count, max(2, min(k, tr.count)), &rng) {
                let q = predict(fit(part.subset(a), l2: l2), part.subset(b))
                for (i, t) in b.enumerated() { inner[t] = q[i] }
            }
            let (lo, hi) = thresholds(inner, part, maxMissed: maxMissed, maxFalseDelete: maxFalseDelete)
            for t in test {
                decidedDelete[t] = heldOut[t] >= hi
                decidedKeep[t] = heldOut[t] <= lo
            }
        }
        let (lo, hi) = thresholds(heldOut, d, maxMissed: maxMissed, maxFalseDelete: maxFalseDelete)
        func count(_ f: (Int) -> Bool) -> Double { Double((0..<n).filter(f).count) }
        let deletes = count { d.y[$0] == 1 }
        let caught = count { decidedDelete[$0] && d.y[$0] == 1 }
        let wrong = count { decidedDelete[$0] && d.y[$0] == 0 }
        let final = fit(d, l2: l2)
        return Combiner(
            featureNames: names, mean: final.mean, scale: final.scale, weights: final.coef,
            bias: final.bias, deleteThreshold: hi, keepThreshold: lo, trainedOn: n,
            generatedAt: Stamp.format(Date(), zone: "+00:00"),
            metrics: [
                "examples": Double(n), "keep_examples": Double(n) - deletes, "delete_examples": deletes,
                "false_deletes": wrong,
                "hand_false_deletes": count { decidedDelete[$0] && d.y[$0] == 0 && d.strict[$0] },
                "hand_examples": count { d.strict[$0] },
                "deletes_caught": caught,
                "delete_precision": caught + wrong > 0 ? caught / (caught + wrong) : 1,
                "delete_recall": caught / max(1, deletes),
                "missed_deletes_kept": count { decidedKeep[$0] && d.y[$0] == 1 },
                "contested_share": count { !decidedDelete[$0] && !decidedKeep[$0] } / Double(n),
            ])
    }
}

/// SplitMix64: repeatable folds and samples.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
