import Foundation

/// Read responsive image candidates as URLs followed by optional descriptors.
/// A comma inside a non-whitespace URL token may belong to a CDN transform,
/// while the comma after its width or density ends the candidate.
public enum ReaderImageSourceSet {
    public static func preferred(in value: String) -> String? {
        guard value.utf8.count <= 128_000 else { return nil }
        var input = value[...]
        var best: (url: String, score: Double)?
        while !input.isEmpty {
            input = input.drop(while: { $0.isWhitespace || $0 == "," })
            guard !input.isEmpty else { break }
            let end = input.firstIndex(where: \.isWhitespace) ?? input.endIndex
            var url = input[..<end]
            input = input[end...]
            var score = 0.0
            if url.last == "," {
                while url.last == "," { url = url.dropLast() }
            } else {
                let separator = input.firstIndex(of: ",") ?? input.endIndex
                let tokens = input[..<separator].split(whereSeparator: \.isWhitespace)
                input = input[separator...]
                guard tokens.count <= 1 else { continue }
                if let token = tokens.first {
                    if token.last == "w", let width = UInt(token.dropLast()), width > 0 {
                        score = Double(width)
                    } else if token.last == "x", let scale = Double(token.dropLast()),
                        scale.isFinite, scale > 0, (scale * 500).isFinite {
                        score = scale * 500
                    } else { continue }
                }
            }
            guard !url.isEmpty, !url.hasPrefix("#") else { continue }
            let raw = String(url)
            guard let candidate = URL(string: raw), candidate.user == nil, candidate.password == nil else { continue }
            if let scheme = candidate.scheme?.lowercased(),
               scheme != "http" && scheme != "https" { continue }
            if score >= (best?.score ?? -1) { best = (raw, score) }
        }
        return best?.url
    }
}
