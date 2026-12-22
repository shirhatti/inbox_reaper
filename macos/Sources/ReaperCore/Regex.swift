import Foundation

/// Thin wrapper over NSRegularExpression with the calls the Python engine uses.
final class Rx: @unchecked Sendable {
    let regex: NSRegularExpression

    init(_ pattern: String, ignoreCase: Bool = false, verbose: Bool = false) {
        var options: NSRegularExpression.Options = []
        if ignoreCase { options.insert(.caseInsensitive) }
        if verbose { options.insert(.allowCommentsAndWhitespace) }
        // Patterns are literals in this module: a bad one is a programming error
        regex = try! NSRegularExpression(pattern: pattern, options: options)
    }

    private func full(_ s: String) -> NSRange { NSRange(location: 0, length: s.utf16.count) }

    func matches(_ s: String) -> Bool { regex.firstMatch(in: s, range: full(s)) != nil }

    /// Match anchored at the start of the string.
    func matchesPrefix(_ s: String) -> Bool {
        regex.firstMatch(in: s, options: .anchored, range: full(s)) != nil
    }

    func matchesWhole(_ s: String) -> Bool {
        regex.firstMatch(in: s, options: .anchored, range: full(s))?.range.length == s.utf16.count
    }

    func count(_ s: String) -> Int { regex.numberOfMatches(in: s, range: full(s)) }

    func all(_ s: String) -> [String] {
        let ns = s as NSString
        return regex.matches(in: s, range: full(s)).map { ns.substring(with: $0.range) }
    }

    /// Capture groups of the first match ("" for groups that did not take part).
    func groups(_ s: String) -> [String]? {
        guard let m = regex.firstMatch(in: s, range: full(s)) else { return nil }
        return Self.captures(m, s as NSString)
    }

    func allGroups(_ s: String) -> [[String]] {
        let ns = s as NSString
        return regex.matches(in: s, range: full(s)).map { Self.captures($0, ns) }
    }

    static func captures(_ m: NSTextCheckingResult, _ ns: NSString) -> [String] {
        (0..<m.numberOfRanges).map {
            let r = m.range(at: $0)
            return r.location == NSNotFound ? "" : ns.substring(with: r)
        }
    }

    func remove(_ s: String) -> String { replace(s) { _ in "" } }

    func replace(_ s: String, limit: Int = .max, _ body: ([String]) -> String) -> String {
        let ns = s as NSString
        let found = regex.matches(in: s, range: full(s)).prefix(limit)
        if found.isEmpty { return s }
        let out = NSMutableString()
        var last = 0
        for m in found {
            out.append(ns.substring(with: NSRange(location: last, length: m.range.location - last)))
            out.append(body(Self.captures(m, ns)))
            last = m.range.location + m.range.length
        }
        out.append(ns.substring(from: last))
        return out as String
    }
}

extension String {
    /// Literal, scalar-wise replacement: Swift treats "\r\n" as one Character,
    /// so Character-based methods would miss it.
    func replacingLiteral(_ target: String, with replacement: String) -> String {
        (self as NSString).replacingOccurrences(
            of: target, with: replacement, options: .literal,
            range: NSRange(location: 0, length: utf16.count))
    }

    func containsLiteral(_ needle: String) -> Bool {
        (self as NSString).range(of: needle, options: .literal).location != NSNotFound
    }

    /// Python's `str.split("\n")`.
    var lineParts: [String] { components(separatedBy: "\n") }

    /// Python's `str.split()`: runs of Unicode whitespace separate the words.
    var words: [String] {
        unicodeScalars.split(whereSeparator: { $0.isPySpace }).map { String(String.UnicodeScalarView($0)) }
    }

    var collapsed: String { words.joined(separator: " ") }

    /// Python's `str.strip()`.
    var stripped: String {
        var s = Substring(self).unicodeScalars
        while let f = s.first, f.isPySpace { s.removeFirst() }
        while let l = s.last, l.isPySpace { s.removeLast() }
        return String(s)
    }

    func stripping(_ set: String) -> String {
        let chars = Set(set.unicodeScalars)
        var s = Substring(self).unicodeScalars
        while let f = s.first, chars.contains(f) { s.removeFirst() }
        while let l = s.last, chars.contains(l) { s.removeLast() }
        return String(s)
    }

    /// (before the last `sep`, after it); ("", self) when absent, like rpartition.
    func rpartition(_ sep: Unicode.Scalar) -> (String, String) {
        let v = unicodeScalars
        guard let i = v.lastIndex(of: sep) else { return ("", self) }
        return (String(v[..<i]), String(v[v.index(after: i)...]))
    }
}

extension Unicode.Scalar {
    var isPySpace: Bool {
        properties.isWhitespace || (0x1C...0x1F).contains(value)
    }
}
