import Foundation

/// Port of Python's strict `email.utils.parseaddr` / `getaddresses`.
public enum Addresses {
    public typealias Address = (name: String, address: String)

    /// Lowercased address of a From-style header ("" when it can't be parsed).
    public static func address(of value: String) -> String { parse(value).address.lowercased() }

    public static func parse(_ value: String) -> Address {
        let addrs = validated(Parser(precheck(value)).list())
        return addrs.count == 1 ? addrs[0] : ("", "")
    }

    static func parseAll(_ values: [String]) -> [Address] {
        let fields = values.map(precheck)
        let result = validated(Parser(fields.joined(separator: ", ")).list())
        let expected = fields.reduce(0) { n, f in
            n + 1 + stripQuoted(f).unicodeScalars.lazy.filter { $0 == "," }.count
        }
        return result.count == expected ? result : [("", "")]
    }

    private static func validated(_ list: [Address]) -> [Address] {
        list.map { $0.address.contains("[") ? ("", "") : $0 }
    }

    private static func precheck(_ v: String) -> String { balanced(v) ? v : "('', '')" }

    private static func escapedChars(_ v: [Unicode.Scalar]) -> [(Int, Unicode.Scalar?)] {
        var out: [(Int, Unicode.Scalar?)] = []
        var escape = false
        for (i, c) in v.enumerated() {
            if escape {
                out.append((i, nil))
                escape = false
            } else if c == "\\" {
                escape = true
            } else {
                out.append((i, c))
            }
        }
        return out
    }

    private static func stripQuoted(_ s: String) -> String {
        guard s.containsLiteral("\"") else { return s }
        let v = Array(s.unicodeScalars)
        var start = 0
        var open: Int?
        var out: [Unicode.Scalar] = []
        for (pos, c) in escapedChars(v) where c == "\"" {
            if let o = open {
                if start != o { out += v[start..<o] }
                start = pos + 1
                open = nil
            } else {
                open = pos
            }
        }
        if start < v.count { out += v[start...] }
        return string(out)
    }

    private static func balanced(_ s: String) -> Bool {
        var opens = 0
        for (_, c) in escapedChars(Array(stripQuoted(s).unicodeScalars)) {
            if c == "(" { opens += 1 }
            if c == ")" {
                opens -= 1
                if opens < 0 { return false }
            }
        }
        return opens == 0
    }

    private final class Parser {
        let f: [Unicode.Scalar]
        var pos = 0
        var comments: [String] = []
        static let specials = Set("()<>@,:;.\"[]".unicodeScalars)
        static let lws = Set(" \t".unicodeScalars)
        static let fws = Set([" ", "\t", "\r", "\n"] as [Unicode.Scalar])
        static let atomEnds = specials.union(fws)
        static let phraseEnds = atomEnds.subtracting(["."])

        init(_ s: String) { f = Array(s.unicodeScalars) }

        func list() -> [Address] {
            var out: [Address] = []
            while pos < f.count {
                let a = address()
                out += a.isEmpty ? [("", "")] : a
            }
            return out
        }

        @discardableResult func skip() -> String {
            var ws: [Unicode.Scalar] = []
            while pos < f.count {
                if Self.fws.contains(f[pos]) {
                    if Self.lws.contains(f[pos]) { ws.append(f[pos]) }
                    pos += 1
                } else if f[pos] == "(" {
                    comments.append(comment())
                } else {
                    break
                }
            }
            return string(ws)
        }

        func address() -> [Address] {
            comments = []
            skip()
            let old = pos
            let oldComments = comments
            let phrases = phraseList()
            skip()
            var out: [Address] = []
            if pos >= f.count {
                if let p = phrases.first { out = [(comments.joined(separator: " "), p)] }
            } else if f[pos] == "." || f[pos] == "@" {
                pos = old
                comments = oldComments
                let spec = addrSpec()
                out = [(comments.joined(separator: " "), spec)]
            } else if f[pos] == ":" {
                pos += 1
                while pos < f.count {
                    skip()
                    if pos < f.count, f[pos] == ";" {
                        pos += 1
                        break
                    }
                    let before = pos
                    out += address()
                    if pos == before { pos += 1 }
                }
            } else if f[pos] == "<" {
                let route = routeAddr()
                let name = phrases.joined(separator: " ")
                out = [
                    (comments.isEmpty ? name : name + " (" + comments.joined(separator: " ") + ")", route)
                ]
            } else if let p = phrases.first {
                out = [(comments.joined(separator: " "), p)]
            } else if Self.specials.contains(f[pos]) {
                pos += 1
            }
            skip()
            if pos < f.count, f[pos] == "," { pos += 1 }
            return out
        }

        func routeAddr() -> String {
            var expectRoute = false
            pos += 1
            skip()
            var spec = ""
            while pos < f.count {
                if expectRoute {
                    _ = domain()
                    expectRoute = false
                } else if f[pos] == ">" {
                    pos += 1
                    break
                } else if f[pos] == "@" {
                    pos += 1
                    expectRoute = true
                } else if f[pos] == ":" {
                    pos += 1
                } else {
                    spec = addrSpec()
                    pos += 1
                    break
                }
                skip()
            }
            return spec
        }

        func addrSpec() -> String {
            var parts: [String] = []
            skip()
            while pos < f.count {
                var preserve = true
                if f[pos] == "." {
                    if let l = parts.last, l.stripped.isEmpty { parts.removeLast() }
                    parts.append(".")
                    pos += 1
                    preserve = false
                } else if f[pos] == "\"" {
                    let q = quoted().replacingLiteral("\\", with: "\\\\").replacingLiteral("\"", with: "\\\"")
                    parts.append("\"\(q)\"")
                } else if Self.atomEnds.contains(f[pos]) {
                    if let l = parts.last, l.stripped.isEmpty { parts.removeLast() }
                    break
                } else {
                    parts.append(atom(Self.atomEnds))
                }
                let ws = skip()
                if preserve, !ws.isEmpty { parts.append(ws) }
            }
            guard pos < f.count, f[pos] == "@" else { return parts.joined() }
            pos += 1
            skip()
            let d = domain()
            return d.isEmpty ? "" : parts.joined() + "@" + d
        }

        func domain() -> String {
            var out = ""
            while pos < f.count {
                if Self.lws.contains(f[pos]) {
                    pos += 1
                } else if f[pos] == "(" {
                    comments.append(comment())
                } else if f[pos] == "[" {
                    out += "[" + delimited(["]", "\r"], comments: false) + "]"
                } else if f[pos] == "." {
                    pos += 1
                    out += "."
                } else if f[pos] == "@" {
                    return ""
                } else if Self.atomEnds.contains(f[pos]) {
                    break
                } else {
                    out += atom(Self.atomEnds)
                }
            }
            return out
        }

        func delimited(_ ends: Set<Unicode.Scalar>, comments allow: Bool) -> String {
            var out: [Unicode.Scalar] = []
            var quote = false
            pos += 1
            while pos < f.count {
                if quote {
                    out.append(f[pos])
                    quote = false
                } else if ends.contains(f[pos]) {
                    pos += 1
                    break
                } else if allow, f[pos] == "(" {
                    out += Array(comment().unicodeScalars)
                    continue
                } else if f[pos] == "\\" {
                    quote = true
                } else {
                    out.append(f[pos])
                }
                pos += 1
            }
            return string(out)
        }

        func quoted() -> String { delimited(["\"", "\r"], comments: false) }
        func comment() -> String { delimited([")", "\r"], comments: true) }

        func atom(_ ends: Set<Unicode.Scalar>) -> String {
            let start = pos
            while pos < f.count, !ends.contains(f[pos]) { pos += 1 }
            return string(f[start..<pos])
        }

        func phraseList() -> [String] {
            var out: [String] = []
            while pos < f.count {
                if Self.fws.contains(f[pos]) {
                    pos += 1
                } else if f[pos] == "\"" {
                    out.append(quoted())
                } else if f[pos] == "(" {
                    comments.append(comment())
                } else if Self.phraseEnds.contains(f[pos]) {
                    break
                } else {
                    out.append(atom(Self.phraseEnds))
                }
            }
            return out
        }
    }
}
