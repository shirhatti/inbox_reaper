import CoreFoundation
import Foundation

/// A parsed MIME message, following Python's `email` package (compat32) closely
/// enough that subjects, senders and bodies come out the same.
final class MIMEMessage {
    typealias Bytes = ArraySlice<UInt8>

    var headers: [(name: String, value: [UInt8])] = []
    var defaultType = "text/plain"
    var parts: [MIMEMessage]?  // nil: a leaf
    var payload: [UInt8] = []

    static func parse(_ data: Data) -> MIMEMessage { Parser([UInt8](data)).run() }

    // MARK: headers

    func raw(_ name: String) -> [UInt8]? {
        let key = name.lowercased()
        return headers.first { $0.name.lowercased() == key }?.value
    }

    /// Header as text; bytes outside ASCII become U+FFFD, like `str(Header)`.
    static func text(_ raw: [UInt8]) -> String {
        string(raw.map { $0 < 128 ? Unicode.Scalar($0) : "\u{FFFD}" })
    }

    func header(_ name: String) -> String? { raw(name).map(Self.text) }

    /// Decoded for display: encoded words, or raw 8-bit text read as UTF-8.
    func decoded(_ name: String) -> String {
        guard let value = raw(name) else { return "" }
        if value.contains(where: { $0 >= 128 }) { return String(decoding: value, as: UTF8.self) }
        return Self.decodeWords(Self.text(value))
    }

    var contentType: String {
        guard let v = header("content-type") else { return defaultType }
        let type = v.components(separatedBy: ";")[0].stripped.lowercased()
        return type.filter { $0 == "/" }.count == 1 ? type : "text/plain"
    }

    var mainType: String { contentType.components(separatedBy: "/")[0] }

    var isAttachment: Bool {
        guard let v = header("content-disposition") else { return false }
        return v.components(separatedBy: ";")[0].stripped.lowercased() == "attachment"
    }

    var filename: String? {
        (param("filename", in: "content-disposition") ?? param("name", in: "content-type"))?.stripped
    }

    func param(_ name: String, in header: String) -> String? {
        guard let value = self.header(header) else { return nil }
        var plain: [String: String] = [:]
        var pieces: [String: [(Int, String, Bool)]] = [:]
        for p in Self.split(value).dropFirst() {
            guard let eq = p.firstIndex(of: "=") else { continue }
            var key = String(p[..<eq]).stripped.lowercased()
            let val = Self.unquote(String(p[p.index(after: eq)...]).stripped)
            guard key.contains("*") else {
                if plain[key] == nil { plain[key] = val }
                continue
            }
            // RFC 2231: name*=charset'lang'text, name*0=..., name*0*=...
            let encoded = key.hasSuffix("*")
            if encoded { key.removeLast() }
            let bits = key.components(separatedBy: "*")
            pieces[bits[0], default: []].append((bits.count > 1 ? Int(bits[1]) ?? 0 : 0, val, encoded))
        }
        if let v = plain[name] { return v }
        guard let found = pieces[name]?.sorted(by: { $0.0 < $1.0 }) else { return nil }
        guard found.contains(where: { $0.2 }) else { return found.map(\.1).joined() }
        var charset = "us-ascii"
        var bytes: [UInt8] = []
        for (i, piece) in found.enumerated() {
            var text = piece.1
            if i == 0, piece.2 {
                let bits = text.components(separatedBy: "'")
                if bits.count >= 3 {
                    if !bits[0].isEmpty { charset = bits[0] }
                    text = bits[2...].joined(separator: "'")
                }
            }
            bytes += piece.2 ? Self.percentDecoded(text) : Array(text.utf8)
        }
        return Charset.decode(bytes, charset)
    }

    private static func percentDecoded(_ s: String) -> [UInt8] {
        let b = Array(s.utf8)
        var out: [UInt8] = []
        var i = 0
        while i < b.count {
            if b[i] == 0x25, i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) {
                out.append(h << 4 | l)
                i += 3
            } else {
                out.append(b[i])
                i += 1
            }
        }
        return out
    }

    static func hex(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: c - 48
        case 65...70: c - 55
        case 97...102: c - 87
        default: nil
        }
    }

    /// Split on ";" outside quotes.
    private static func split(_ s: String) -> [String] {
        var out: [String] = []
        var cur: [Unicode.Scalar] = []
        var quoted = false
        var last: Unicode.Scalar = " "
        for c in s.unicodeScalars {
            if c == "\"", last != "\\" { quoted.toggle() }
            if c == ";", !quoted {
                out.append(string(cur))
                cur = []
            } else {
                cur.append(c)
            }
            last = c
        }
        return out + [string(cur)]
    }

    private static func unquote(_ s: String) -> String {
        guard s.unicodeScalars.count > 1 else { return s }
        if s.hasPrefix("\""), s.hasSuffix("\"") {
            return String(s.dropFirst().dropLast())
                .replacingLiteral("\\\\", with: "\\").replacingLiteral("\\\"", with: "\"")
        }
        if s.hasPrefix("<"), s.hasSuffix(">") { return String(s.dropFirst().dropLast()) }
        return s
    }

    // MARK: encoded words (RFC 2047)

    private static let encodedWord = Rx(#"=\?([^?]*?)\?([qQbB])\?(.*?)\?="#)

    static func decodeWords(_ header: String) -> String {
        guard header.containsLiteral("=?"), encodedWord.matches(header) else { return header }
        struct Word {
            var text: String
            var encoding: String?
            var charset: String?
        }
        var words: [Word] = []
        for line in splitLines(header) {
            let ns = line as NSString
            var last = 0
            var first = true
            func plain(_ s: String) {
                var t = s
                if first { while let c = t.unicodeScalars.first, c.isPySpace { t.unicodeScalars.removeFirst() } }
                first = false
                if !t.isEmpty { words.append(Word(text: t)) }
            }
            for m in encodedWord.regex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                plain(ns.substring(with: NSRange(location: last, length: m.range.location - last)))
                let g = Rx.captures(m, ns)
                words.append(Word(text: g[3], encoding: g[2].lowercased(), charset: g[1].lowercased()))
                last = m.range.location + m.range.length
            }
            plain(ns.substring(from: last))
        }
        var keep: [Word] = []
        for (n, w) in words.enumerated() {
            // Whitespace between two encoded words is not part of the text
            let separator =
                n >= 1 && n + 1 < words.count && words[n - 1].encoding != nil
                && words[n + 1].encoding != nil && !w.text.isEmpty && w.text.stripped.isEmpty
            if !separator { keep.append(w) }
        }
        var runs: [([UInt8], String?)] = []
        for w in keep {
            let bytes: [UInt8] =
                switch w.encoding {
                case "q": quotedPrintable(Array(w.text.replacingLiteral("_", with: " ").utf8), header: true)
                case "b": base64(Array(w.text.utf8))
                default: rawUnicodeEscape(w.text)
                }
            if let l = runs.last, l.1 == w.charset {
                runs[runs.count - 1].0 += (w.charset == nil ? [0x20] : []) + bytes
            } else {
                runs.append((bytes, w.charset))
            }
        }
        return runs.map { Charset.decode($0.0, $0.1 ?? "utf-8") }.joined()
    }

    private static func rawUnicodeEscape(_ s: String) -> [UInt8] {
        s.unicodeScalars.flatMap { c -> [UInt8] in
            if c.value < 256 { return [UInt8(c.value)] }
            if c.value < 0x10000 { return Array(String(format: "\\u%04x", c.value).utf8) }
            return Array(String(format: "\\U%08x", c.value).utf8)
        }
    }

    static func splitLines(_ s: String) -> [String] {
        var out: [String] = []
        var cur: [Unicode.Scalar] = []
        let v = Array(s.unicodeScalars)
        var i = 0
        while i < v.count {
            if v[i] == "\r" || v[i] == "\n" {
                out.append(string(cur))
                cur = []
                if v[i] == "\r", i + 1 < v.count, v[i + 1] == "\n" { i += 1 }
            } else {
                cur.append(v[i])
            }
            i += 1
        }
        if !cur.isEmpty { out.append(string(cur)) }
        return out
    }

    // MARK: transfer encodings

    static func quotedPrintable(_ b: [UInt8], header: Bool = false) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var i = 0
        while i < b.count {
            guard b[i] == 0x3D else {
                out.append(b[i])
                i += 1
                continue
            }
            if i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) {
                out.append(h << 4 | l)
                i += 3
            } else if header {
                out.append(b[i])
                i += 1
            } else if i + 1 >= b.count {
                break
            } else if b[i + 1] == 0x0A || b[i + 1] == 0x0D {
                i += 1
                while i < b.count, b[i] != 0x0A { i += 1 }
                i += 1
            } else {
                out.append(0x3D)
                i += b[i + 1] == 0x3D ? 2 : 1
            }
        }
        return out
    }

    static func base64(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count * 3 / 4)
        var acc: UInt32 = 0
        var quad = 0
        var pads = 0
        for c in b {
            let v: UInt8
            switch c {
            case 65...90: v = c - 65
            case 97...122: v = c - 71
            case 48...57: v = c + 4
            case 43: v = 62
            case 47: v = 63
            case 61:
                pads += 1
                if quad >= 2, quad + pads >= 4 { return out }
                continue
            default: continue
            }
            pads = 0
            acc = acc << 6 | UInt32(v)
            quad += 1
            // 12, 18, 24 bits read so far: the newest whole byte starts 4, 2, 0 bits up
            if quad > 1 { out.append(UInt8(truncatingIfNeeded: acc >> UInt32(8 - 2 * quad))) }
            if quad == 4 {
                quad = 0
                acc = 0
            }
        }
        return out
    }

    /// Decoded text of a leaf part.
    var text: String {
        guard parts == nil, !payload.isEmpty else { return "" }
        let cte = (header("content-transfer-encoding") ?? "").stripped.lowercased()
        let bytes =
            switch cte {
            case "quoted-printable": Self.quotedPrintable(payload)
            case "base64": Self.base64(payload)
            default: payload
            }
        return Charset.decode(bytes, param("charset", in: "content-type")?.lowercased() ?? "utf-8")
    }

    var walk: [MIMEMessage] { [self] + (parts ?? []).flatMap(\.walk) }

    // MARK: parser

    private final class Parser {
        let b: [UInt8]
        var lines: [Range<Int>] = []
        var next = 0
        var boundaries: [[UInt8]] = []

        init(_ bytes: [UInt8]) {
            b = bytes
            var start = 0
            var i = 0
            while i < b.count {
                if b[i] == 0x0A || b[i] == 0x0D {
                    if b[i] == 0x0D, i + 1 < b.count, b[i + 1] == 0x0A { i += 1 }
                    lines.append(start..<(i + 1))
                    start = i + 1
                }
                i += 1
            }
            if start < b.count { lines.append(start..<b.count) }
        }

        func run() -> MIMEMessage { message(defaultType: "text/plain") }

        /// nil: not this boundary; false: a separator; true: the closing one.
        func boundary(_ r: Range<Int>, _ sep: [UInt8]) -> Bool? {
            guard r.count >= sep.count, b[r].starts(with: sep) else { return nil }
            var rest = b[(r.lowerBound + sep.count)..<r.upperBound]
            let end = rest.starts(with: [0x2D, 0x2D])
            if end { rest = rest.dropFirst(2) }
            return rest.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D } ? end : nil
        }

        /// The next line, or nil at the end or at an enclosing part's boundary.
        func line() -> Range<Int>? {
            guard next < lines.count else { return nil }
            let r = lines[next]
            if b[r].starts(with: [0x2D, 0x2D]), boundaries.contains(where: { boundary(r, $0) != nil }) {
                return nil
            }
            next += 1
            return r
        }

        static func isBlank(_ s: Bytes) -> Bool { s.first == 0x0A || s.first == 0x0D }

        static func isHeader(_ s: Bytes) -> Bool {
            guard let f = s.first else { return false }
            if f == 0x20 || f == 0x09 || s.starts(with: Array("From ".utf8)) { return true }
            for c in s {
                if c == 0x3A { return true }
                if c < 0x21 || c > 0x7E { return false }
            }
            return false
        }

        func message(defaultType: String) -> MIMEMessage {
            let m = MIMEMessage()
            m.defaultType = defaultType
            var headerLines: [Range<Int>] = []
            while let r = line() {
                if !Self.isHeader(b[r]) {
                    if !Self.isBlank(b[r]) { next -= 1 }
                    break
                }
                headerLines.append(r)
            }
            var name: String?
            var value: [UInt8] = []
            func finish() {
                guard let n = name else { return }
                var v = value[...]
                while let c = v.first, [0x20, 0x09, 0x0D, 0x0A].contains(c) { v.removeFirst() }
                while let c = v.last, c == 0x0D || c == 0x0A { v.removeLast() }
                m.headers.append((n, Array(v)))
                name = nil
            }
            for r in headerLines {
                let s = b[r]
                if s.first == 0x20 || s.first == 0x09 {
                    if name != nil { value += s }
                    continue
                }
                finish()
                guard let colon = s.firstIndex(of: 0x3A), colon > r.lowerBound,
                    !(s.starts(with: Array("From ".utf8)))
                else { continue }
                name = String(decoding: s[r.lowerBound..<colon], as: UTF8.self)
                value = Array(s[(colon + 1)...])
            }
            finish()

            if m.contentType == "message/delivery-status" {
                while line() != nil {}
                m.parts = [MIMEMessage()]
            } else if m.mainType == "message" {
                m.parts = [message(defaultType: "text/plain")]
            } else if m.mainType == "multipart", let name = m.param("boundary", in: "content-type") {
                multipart(m, separator: Array("--\(name.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression))".utf8))
            } else {
                m.payload = rest()
            }
            return m
        }

        func rest() -> [UInt8] {
            guard let first = line() else { return [] }
            var end = first.upperBound
            while let r = line() { end = r.upperBound }
            return Array(b[first.lowerBound..<end])
        }

        func multipart(_ m: MIMEMessage, separator: [UInt8]) {
            var parts: [MIMEMessage] = []
            var preamble: [UInt8] = []
            var inPreamble = true
            while let r = line() {
                guard let isEnd = boundary(r, separator) else {
                    if inPreamble { preamble += b[r] }
                    continue
                }
                if isEnd { break }
                inPreamble = false
                while let again = line() {
                    if boundary(again, separator) == nil {
                        next -= 1
                        break
                    }
                }
                boundaries.append(separator)
                let part = message(
                    defaultType: m.contentType == "multipart/digest" ? "message/rfc822" : "text/plain")
                boundaries.removeLast()
                // The newline before a boundary belongs to the boundary
                var last = part
                while let l = last.parts?.last, last.mainType != "multipart" { last = l }
                if last.payload.last == 0x0A { last.payload.removeLast() }
                if last.payload.last == 0x0D { last.payload.removeLast() }
                parts.append(part)
            }
            if inPreamble { m.payload = preamble } else { m.parts = parts }
            while line() != nil {}  // the epilogue
        }
    }
}

enum Charset {
    static let cp1252: [UInt32] = [
        0x20AC, 0xFFFD, 0x201A, 0x192, 0x201E, 0x2026, 0x2020, 0x2021, 0x2C6, 0x2030, 0x160, 0x2039,
        0x152, 0xFFFD, 0x17D, 0xFFFD, 0xFFFD, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x2DC, 0x2122, 0x161, 0x203A, 0x153, 0xFFFD, 0x17E, 0x178,
    ]

    /// Decode with replacement characters, like Python's `errors="replace"`.
    static func decode(_ bytes: [UInt8], _ name: String) -> String {
        let label = name.stripped.lowercased().replacingLiteral("_", with: "-")
        switch label {
        case "utf-8", "utf8", "": return String(decoding: bytes, as: UTF8.self)
        case "us-ascii", "ascii", "ansi-x3.4-1968", "646":
            return string(bytes.map { $0 < 128 ? Unicode.Scalar($0) : "\u{FFFD}" })
        case "iso-8859-1", "iso8859-1", "latin1", "latin-1", "l1":
            return string(bytes.map { Unicode.Scalar($0) })
        case "windows-1252", "cp1252", "cp-1252", "1252":
            return string(
                bytes.map {
                    (0x80...0x9F).contains($0) ? Unicode.Scalar(cp1252[Int($0) - 0x80])! : Unicode.Scalar($0)
                })
        default:
            let cf = CFStringConvertIANACharSetNameToEncoding(label as CFString)
            if cf != kCFStringEncodingInvalidId,
                let s = CFStringCreateWithBytes(nil, bytes, bytes.count, cf, false)
            {
                return s as String
            }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}
