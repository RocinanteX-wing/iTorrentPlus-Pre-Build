import Foundation

/// Removes secrets from a log message. Stricter than `URLRedaction`: download links often carry their access token in
/// the path, so of a web address only the scheme, the host and a short file extension are kept.
public enum LogSanitizer {
    public static func scrub(_ message: String) -> String {
        var text = replace(message, "magnet:\\?[^\\s\"'<>]+") { _ in "magnet:…" }
        text = replace(text, "\\b(?:https?|wss?|udp|ftp)://[^\\s\"'<>)\\]}]+") { shortened($0) }
        text = replace(text, "\\b(?:proxy-authorization|authorization|set-cookie|cookie|x-api-key|x-auth-token|x-csrf-token|api-key)\\b[\"']?\\s*[:=][^\\n]*") {
            let name = $0.prefix { $0 != ":" && $0 != "=" && $0 != "\"" && $0 != "'" && $0 != " " }
            return "\(name): <redacted>"
        }
        return text
    }

    private static func shortened(_ address: String) -> String {
        // Punctuation after an address belongs to the sentence.
        var url = Substring(address)
        var tail = ""
        while let last = url.last, ".,;:!".contains(last) {
            tail = String(last) + tail
            url = url.dropLast()
        }
        guard let separator = url.range(of: "://") else { return "<url>" + tail }
        let scheme = url[..<separator.lowerBound]
        let rest = url[separator.upperBound...]
        let authority = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        let host = authority.split(separator: "@").last.map(String.init) ?? ""
        let remainder = rest.dropFirst(authority.count)
        var out = "\(scheme)://\(host)"
        if !remainder.isEmpty, remainder != "/" {
            out += "/…"
            let path = remainder.prefix { $0 != "?" && $0 != "#" }
            let name = path.split(separator: "/").last ?? ""
            if let dot = name.lastIndex(of: ".") {
                let ext = name[name.index(after: dot)...]
                if (1...5).contains(ext.count), ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                    out += ".\(ext)"
                }
            }
        }
        return out + tail
    }

    private static func replace(_ text: String, _ pattern: String, _ transform: (String) -> String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let source = text as NSString
        var result = ""
        var copied = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: copied, length: match.range.location - copied))
            result += transform(source.substring(with: match.range))
            copied = match.range.location + match.range.length
        }
        return result + source.substring(from: copied)
    }
}
