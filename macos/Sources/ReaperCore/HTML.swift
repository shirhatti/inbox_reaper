import Foundation

enum HTMLEntities {
    static let table: [String: String] = {
        var t: [String: String] = [:]
        for item in HTMLEntityTable.raw.split(whereSeparator: \.isWhitespace) {
            let eq = item.lastIndex(of: "=")!
            let value = item[item.index(after: eq)...].split(separator: ",")
                .map { Unicode.Scalar(UInt32($0, radix: 16)!)! }
            t[String(item[..<eq])] = string(value)
        }
        return t
    }()

    private static let windows1252: [UInt32: UInt32] = [
        0: 0xFFFD, 13: 13, 128: 0x20AC, 129: 0x81, 130: 0x201A, 131: 0x192, 132: 0x201E, 133: 0x2026,
        134: 0x2020, 135: 0x2021, 136: 0x2C6, 137: 0x2030, 138: 0x160, 139: 0x2039, 140: 0x152,
        141: 0x8D, 142: 0x17D, 143: 0x8F, 144: 0x90, 145: 0x2018, 146: 0x2019, 147: 0x201C,
        148: 0x201D, 149: 0x2022, 150: 0x2013, 151: 0x2014, 152: 0x2DC, 153: 0x2122, 154: 0x161,
        155: 0x203A, 156: 0x153, 157: 0x9D, 158: 0x17E, 159: 0x178,
    ]

    private static func isInvalid(_ n: UInt32) -> Bool {
        (0x1...0x8).contains(n) || (0xE...0x1F).contains(n) || (0x7F...0x9F).contains(n)
            || (0xFDD0...0xFDEF).contains(n) || n == 0xB || (n & 0xFFFE) == 0xFFFE
    }

    private static let charref = Rx(#"&(#[0-9]+;?|#[xX][0-9a-fA-F]+;?|[^\t\n\f <&#;]{1,32};?)"#)

    private static let attributeRef = Rx(#"&(#[0-9]+|#[xX][0-9a-fA-F]+|[a-zA-Z][a-zA-Z0-9]*)[;=]?"#)

    /// In attributes a named reference counts only when exact and not followed
    /// by "=", so `?a=1&copy=2` stays a URL.
    static func unescapeAttribute(_ s: String) -> String {
        guard s.containsLiteral("&") else { return s }
        return attributeRef.replace(s) { m in
            let known = !m[0].hasSuffix("=") && table[String(m[0].dropFirst())] != nil
            return m[0].hasPrefix("&#") || known ? unescape(m[0]) : m[0]
        }
    }

    /// Python's `html.unescape`.
    static func unescape(_ s: String) -> String {
        guard s.containsLiteral("&") else { return s }
        return charref.replace(s) { m in
            let name = m[1]
            if name.hasPrefix("#") {
                let hex = name.dropFirst().lowercased().hasPrefix("x")
                let digits = name.dropFirst(hex ? 2 : 1).filter { $0 != ";" }
                guard let n = UInt32(digits, radix: hex ? 16 : 10) else { return "\u{FFFD}" }
                if let fixed = windows1252[n] { return string([Unicode.Scalar(fixed)!]) }
                if (0xD800...0xDFFF).contains(n) || n > 0x10FFFF { return "\u{FFFD}" }
                if isInvalid(n) { return "" }
                return string([Unicode.Scalar(n)!])
            }
            if let v = table[name] { return v }
            let v = Array(name.unicodeScalars)
            if v.count > 2 {
                for x in stride(from: v.count - 1, to: 1, by: -1) {
                    if let hit = table[string(v[..<x])] { return hit + string(v[x...]) }
                }
            }
            return "&" + name
        }
    }
}

/// Tolerant HTML tokenizer following Python's `html.parser` rules.
enum HTMLScanner {
    enum Event {
        case text(String)
        case start(String, [(String, String)])
        case end(String)
    }

    struct Structure {
        var links: [String] = []
        var images = 0
        var trackingPixels = 0
    }

    /// Text outside script and style elements.
    static func text(_ markup: String) -> String {
        var out = ""
        var skipping = false
        scan(markup) { event in
            switch event {
            case .text(let t): if !skipping { out += t }
            case .start(let tag, _): if tag == "script" || tag == "style" { skipping = true }
            case .end(let tag): if tag == "script" || tag == "style" { skipping = false }
            }
        }
        return out
    }

    static func structure(_ markup: String) -> Structure {
        var r = Structure()
        scan(markup) { event in
            guard case .start(let tag, let attrs) = event else { return }
            var a: [String: String] = [:]
            for (k, v) in attrs { a[k] = v }
            if tag == "a" {
                let href = a["href"] ?? ""
                if href.hasPrefix("http://") || href.hasPrefix("https://"),
                    r.links.count < TextUtils.maxLinks
                {
                    r.links.append(TextUtils.realURL(href))
                }
            } else if tag == "img" {
                r.images += 1
                let style = (a["style"] ?? "").replacingLiteral(" ", with: "").lowercased()
                let tiny = ["width", "height"].allSatisfy { dim in
                    var v = Array((a[dim] ?? "").stripped.unicodeScalars)
                    while let l = v.last, l == "p" || l == "x" { v.removeLast() }
                    return ["0", "1", "2"].contains(string(v))
                }
                if tiny || style.containsLiteral("display:none") { r.trackingPixels += 1 }
            }
        }
        return r
    }

    private static let rawText: Set<String> = ["script", "style", "xmp", "iframe", "noembed", "noframes"]
    private static let escapableRawText: Set<String> = ["textarea", "title"]

    private static func isSpace(_ c: Unicode.Scalar) -> Bool {
        c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\u{0C}"
    }
    private static func isLetter(_ c: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(c) || ("A"..."Z").contains(c)
    }

    /// End of the tag whose name starts at `i` (past ">"), or nil if unfinished.
    private static func tagEnd(_ v: [Unicode.Scalar], _ start: Int) -> Int? {
        var i = start
        let n = v.count
        while i < n, !isSpace(v[i]), v[i] != "/", v[i] != ">" { i += 1 }
        while i < n {
            while i < n, isSpace(v[i]) || v[i] == "/" { i += 1 }
            guard i < n else { return nil }
            if v[i] == ">" { return i + 1 }
            i += 1  // the first character of a name may be "="
            while i < n, !isSpace(v[i]), v[i] != "/", v[i] != "=", v[i] != ">" { i += 1 }
            var j = i
            while j < n, isSpace(v[j]) { j += 1 }
            guard j < n, v[j] == "=" else { continue }
            j += 1
            while j < n, isSpace(v[j]) { j += 1 }
            guard j < n else { return nil }
            if v[j] == "\"" || v[j] == "'" {
                let quote = v[j]
                j += 1
                while j < n, v[j] != quote { j += 1 }
                guard j < n else { return nil }
                i = j + 1
            } else {
                while j < n, !isSpace(v[j]), v[j] != ">" { j += 1 }
                i = j
            }
        }
        return nil
    }

    private static func parseTag(_ v: ArraySlice<Unicode.Scalar>) -> (String, [(String, String)], Bool) {
        let s = Array(v)
        var i = 0
        let n = s.count - 1  // without ">"
        while i < n, !isSpace(s[i]), s[i] != "/" { i += 1 }
        let name = string(s[..<i]).lowercased()
        var attrs: [(String, String)] = []
        while i < n {
            while i < n, isSpace(s[i]) || s[i] == "/" { i += 1 }
            guard i < n else { break }
            let nameStart = i
            i += 1
            while i < n, !isSpace(s[i]), s[i] != "/", s[i] != "=" { i += 1 }
            let key = string(s[nameStart..<i]).lowercased()
            var j = i
            while j < n, isSpace(s[j]) { j += 1 }
            guard j < n, s[j] == "=" else {
                attrs.append((key, ""))
                continue
            }
            j += 1
            while j < n, isSpace(s[j]) { j += 1 }
            var value: ArraySlice<Unicode.Scalar> = []
            if j < n, s[j] == "\"" || s[j] == "'" {
                let quote = s[j]
                let from = j + 1
                j = from
                while j < n, s[j] != quote { j += 1 }
                value = s[from..<j]
                j += 1
            } else {
                let from = j
                while j < n, !isSpace(s[j]) { j += 1 }
                value = s[from..<j]
            }
            i = j
            attrs.append((key, HTMLEntities.unescapeAttribute(string(value))))
        }
        return (name, attrs, n > 0 && s[n - 1] == "/")
    }

    static func scan(_ markup: String, _ emit: (Event) -> Void) {
        let v = Array(markup.unicodeScalars)
        let n = v.count
        var i = 0
        func starts(_ p: String, at k: Int) -> Bool {
            var j = k
            for c in p.unicodeScalars {
                guard j < n, v[j] == c else { return false }
                j += 1
            }
            return true
        }
        while i < n {
            var j = i
            while j < n, v[j] != "<" { j += 1 }
            if j > i { emit(.text(HTMLEntities.unescape(string(v[i..<j])))) }
            i = j
            guard i < n else { break }
            if i + 1 < n, isLetter(v[i + 1]) {
                guard let end = tagEnd(v, i + 1) else { break }
                let (name, attrs, selfClosing) = parseTag(v[(i + 1)..<end])
                emit(.start(name, attrs))
                i = end
                if selfClosing {
                    emit(.end(name))
                } else if name == "plaintext" {
                    emit(.text(string(v[i...])))
                    return
                } else if rawText.contains(name) || escapableRawText.contains(name) {
                    // Raw text runs to the matching end tag
                    let close = Array(name.unicodeScalars)
                    var k = i
                    var found = false
                    while k < n {
                        if v[k] == "<", k + 1 < n, v[k + 1] == "/", k + 2 + close.count <= n,
                            (0..<close.count).allSatisfy({
                                String(v[k + 2 + $0]).lowercased() == String(close[$0])
                            }),
                            k + 2 + close.count == n || isSpace(v[k + 2 + close.count])
                                || v[k + 2 + close.count] == "/" || v[k + 2 + close.count] == ">"
                        {
                            found = true
                            break
                        }
                        k += 1
                    }
                    if k > i {
                        let raw = string(v[i..<k])
                        emit(.text(escapableRawText.contains(name) ? HTMLEntities.unescape(raw) : raw))
                    }
                    i = k
                    if !found { return }
                }
            } else if starts("</", at: i) {
                if i + 2 < n, isLetter(v[i + 2]) {
                    guard let end = tagEnd(v, i + 2) else { break }
                    emit(.end(parseTag(v[(i + 2)..<end]).0))
                    i = end
                } else if i + 2 == n {
                    emit(.text("</"))
                    return
                } else {
                    guard let gt = v[i...].firstIndex(of: ">") else { return }
                    i = gt + 1
                }
            } else if starts("<!--", at: i) {
                if starts(">", at: i + 4) {
                    i += 5
                } else if starts("->", at: i + 4) {
                    i += 6
                } else {
                    let a = find(v, "-->", from: i + 4)
                    let b = find(v, "--!>", from: i + 4)
                    if let a, a <= (b ?? .max) {
                        i = a + 3
                    } else if let b {
                        i = b + 4
                    } else {
                        return
                    }
                }
            } else if starts("<!", at: i) || starts("<?", at: i) {
                guard let gt = v[i...].firstIndex(of: ">") else { return }
                i = gt + 1
            } else {
                emit(.text("<"))
                i += 1
            }
        }
    }
}
