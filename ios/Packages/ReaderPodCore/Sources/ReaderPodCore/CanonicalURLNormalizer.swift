import Foundation

/// Single source of truth for canonical article URL deduplication keys and tracking-parameter cleanup
/// shared across RSS/RSSHub ingestion, library deduplication, cloud sync merge, Discover matching,
/// and audio/reader article identity.
public enum CanonicalURLNormalizer: Sendable {
    public static let trackingQueryParams: Set<String> = [
        "fbclid",
        "gclid",
        "dclid",
        "msclkid",
        "yclid",
        "igshid",
        "twclid",
        "ref",
        "ref_src",
        "ref_url",
        "spm",
        "si",
        "s",
        "t",
        "mc_cid",
        "mc_eid",
        "from",
        "isappinstalled",
        "feature",
        "share_id",
    ]

    public static func isTrackingQueryParam(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasPrefix("utm_") || trackingQueryParams.contains(lower)
    }

    /// Produces a deterministic, idempotent deduplication key for any article URL:
    /// - Scheme-agnostic for `http://` and `https://` (`host + path + sorted non-tracking query`)
    /// - Preserves custom non-HTTP(S) schemes (e.g. `readerpod-mail://`, `rsshub://`, `file://`)
    /// - Strips `www.` host prefix and default ports (`:80`, `:443`)
    /// - Strips trailing slashes, fragments, and tracking query parameters
    /// - Deterministically sorts remaining query parameters
    public static func normalizedKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var parsedComponents = URLComponents(string: trimmed)
        let inferredHTTP: Bool
        if let comps = parsedComponents, comps.scheme == nil, comps.host == nil,
           !trimmed.contains("://"), !trimmed.hasPrefix("/") {
            parsedComponents = URLComponents(string: "https://\(trimmed)")
            inferredHTTP = true
        } else {
            inferredHTTP = false
        }

        guard var components = parsedComponents else {
            var fallback = trimmed.lowercased()
            while fallback.hasSuffix("/") {
                fallback.removeLast()
            }
            return fallback
        }

        let schemeLower = components.scheme?.lowercased()
        let isHTTPFamily = inferredHTTP || schemeLower == "http" || schemeLower == "https"

        if let rawHost = components.host?.lowercased(), !rawHost.isEmpty {
            if rawHost.hasPrefix("www.") {
                let stripped = String(rawHost.dropFirst(4))
                components.host = stripped.contains(".") ? stripped : rawHost
            } else {
                components.host = rawHost
            }
        }

        if isHTTPFamily {
            if components.port == 80 && schemeLower == "http" {
                components.port = nil
            } else if components.port == 443 && (schemeLower == "https" || inferredHTTP) {
                components.port = nil
            }
        }

        components.fragment = nil

        if let queryItems = components.queryItems {
            let kept = queryItems
                .filter { !isTrackingQueryParam($0.name) }
                .sorted { lhs, rhs in
                    let ln = lhs.name.lowercased()
                    let rn = rhs.name.lowercased()
                    if ln != rn { return ln < rn }
                    return (lhs.value ?? "") < (rhs.value ?? "")
                }
            components.queryItems = kept.isEmpty ? nil : kept
        }

        while components.path.hasSuffix("/") {
            components.path.removeLast()
        }

        if isHTTPFamily, let host = components.host, !host.isEmpty {
            var key = host
            if let port = components.port {
                key += ":\(port)"
            }
            if !components.path.isEmpty {
                key += components.path.hasPrefix("/") ? components.path : "/\(components.path)"
            }
            if let percentEncodedQuery = components.percentEncodedQuery, !percentEncodedQuery.isEmpty {
                key += "?\(percentEncodedQuery)"
            }
            return key.lowercased()
        }

        components.scheme = schemeLower
        var result = (components.string ?? trimmed).lowercased()
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    /// Canonicalizes a fetchable URL string while keeping its `http`/`https` scheme intact
    /// and stripping tracking parameters, fragments, and redundant trailing slashes.
    public static func canonicalizedFetchURLString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        while components.path.count > 1 && components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        if components.path == "/" {
            components.path = ""
        }
        if let queryItems = components.queryItems {
            let filtered = queryItems.filter { !isTrackingQueryParam($0.name) }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        components.fragment = nil
        return components.string ?? url.absoluteString
    }
}
