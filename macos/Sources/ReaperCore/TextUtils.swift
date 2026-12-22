import Foundation

/// Turns raw email bodies into compact plain text. Matches the Python
/// `text_utils` module exactly, because cached AI answers are keyed by the text.
public enum TextUtils {
    static let maxLinks = 100

    private static let base64Image = Rx(#"data:image/[^;]+;base64,[A-Za-z0-9+/=]+"#)
    private static let hspace = Rx(#"[ \t]+"#)
    private static let blankLines = Rx(#"\n\s*\n\s*\n+"#)
    private static let url = Rx(#"https?://[^\s<>"'\])]+"#)
    private static let invisible = Rx(
        "[\\u00ad\\u034f\\u061c\\u115f\\u1160\\u17b4\\u17b5\\u180e\\u200b-\\u200f\\u2060-\\u2064\\ufeff]")
    private static let cssAtRule = Rx(
        #"@(media|font-face|supports|page|keyframes|-[a-z-]+)[^{};]*\{(?:[^{}]|\{[^{}]*\})*\}|@(import|charset)[^;{}]*;"#,
        ignoreCase: true)
    private static let compound =
        #"(?=[a-z*.#\[:])(?:[a-z][a-z0-9-]*|\*)?(?:[.#][\w-]+|\[[^\]\n]*\]|::?[\w-]+(?:\([^)\n]*\))?)*"#
    private static let cssRule = Rx(
        #"(?<![\w.#\[:-])"# + compound + #"(?:\s*[>+~,]\s*"# + compound + #"|[ \t]+"# + compound
            + #")*\s*\{\s*(?:[-a-zA-Z]+\s*:[^;{}]*;\s*)*[-a-zA-Z]+\s*:[^;{}]*;?\s*\}"#)
    private static let mimePreamble = Rx(
        #"\A\s*(?:(?:content-[\w-]+|mime-version):[^\n]*\n(?:[ \t][^\n]*\n)*)+\r?\n"#,
        ignoreCase: true)

    // MARK: URLs

    /// Host part of a URL as written (Python's `urlparse(url).netloc`).
    static func netloc(_ url: String) -> String {
        let v = Array(url.unicodeScalars)
        guard let start = find(v, "//") else { return "" }
        var end = start + 2
        while end < v.count, !"/?#".unicodeScalars.contains(v[end]) { end += 1 }
        return string(v[(start + 2)..<end])
    }

    /// Undo Outlook Safe Links wrapping to recover the destination URL.
    static func realURL(_ url: String) -> String {
        guard netloc(url).hasSuffix("safelinks.protection.outlook.com"),
            let q = url.firstIndex(of: "?")
        else { return url }
        let query = url[url.index(after: q)...].split(separator: "#", maxSplits: 1).first ?? ""
        for pair in query.split(separator: "&") where pair.hasPrefix("url=") {
            let raw = pair.dropFirst(4).replacingOccurrences(of: "+", with: " ")
            if let value = raw.removingPercentEncoding, !value.isEmpty { return value }
        }
        return url
    }

    public static func urlDomain(_ url: String) -> String {
        var host = netloc(realURL(url)).lowercased().rpartition("@").1
        host = host.components(separatedBy: ":")[0]
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    public static func compactURLs(_ text: String) -> String {
        guard text.containsLiteral("http") else { return text }
        return url.replace(text) { m in
            let d = urlDomain(m[0])
            return "[link: \(d.isEmpty ? "url" : d)]"
        }
    }

    static func findURLs(_ text: String) -> [String] {
        Array(url.all(text).map(realURL).prefix(maxLinks))
    }

    // MARK: HTML to text

    static func stripCSS(_ input: String) -> String {
        guard input.containsLiteral("{") || input.containsLiteral("@") else { return input }
        var text = cssAtRule.remove(input)
        while true {
            let next = cssRule.remove(text)
            if next == text { return text }
            text = next
        }
    }

    static func stripMIMEPreamble(_ text: String) -> String {
        mimePreamble.replace(text.replacingLiteral("\r\n", with: "\n"), limit: 1) { _ in "" }
    }

    static func stripHTML(_ input: String) -> String {
        let text = invisible.remove(
            input.containsLiteral("data:image") ? base64Image.remove(input) : input)
        guard text.containsLiteral("<") else { return stripCSS(text) }
        var plain = HTMLEntities.unescape(HTMLScanner.text(text))
        plain = hspace.replace(stripCSS(plain)) { _ in " " }
        plain = blankLines.replace(plain) { _ in "\n\n" }
        return plain.lineParts.map(\.stripped).joined(separator: "\n").stripped
    }

    /// Plain text cut in the middle, so the opening and the footer both survive.
    public static func truncateSymmetric(_ text: String, max: Int = 2000) -> String {
        let clean = compactURLs(stripHTML(text))
        let v = Array(clean.unicodeScalars)
        if v.count <= max { return clean }
        let marker = "\n\n[... content truncated ...]\n\n"
        let available = max - marker.unicodeScalars.count
        let start = available / 2
        return string(v[..<start]) + marker + string(v[(v.count - (available - start))...])
    }
}

func string<S: Sequence>(_ s: S) -> String where S.Element == Unicode.Scalar {
    var v = String.UnicodeScalarView()
    v.append(contentsOf: s)
    return String(v)
}

func find(_ v: [Unicode.Scalar], _ needle: String, from: Int = 0) -> Int? {
    let n = Array(needle.unicodeScalars)
    guard v.count >= n.count, from <= v.count - n.count else { return nil }
    outer: for i in from...(v.count - n.count) {
        for j in 0..<n.count where v[i + j] != n[j] { continue outer }
        return i
    }
    return nil
}
