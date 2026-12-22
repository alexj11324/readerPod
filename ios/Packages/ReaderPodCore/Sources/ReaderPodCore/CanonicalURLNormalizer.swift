import Foundation

/// Single source of truth for canonical article URL deduplication keys and tracking-parameter cleanup
/// shared across RSS/RSSHub ingestion, library deduplication, cloud sync merge, Discover matching,
/// and audio/reader article identity.
public enum CanonicalURLNormalizer: Sendable {
    /// Universally non-semantic tracking query parameters safe to strip on any host.
    public static let globalTrackingQueryParams: Set<String> = [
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
        "mc_cid",
        "mc_eid",
        "share_id",
    ]

    /// Ambiguous short/generic parameters that are only tracking parameters on specific known hosts
    /// (e.g. `?t=12345` is a forum topic ID on phpBB and `?s=swift` is a WordPress search query,
    /// so these MUST NOT be stripped globally).
    private static let hostScopedTrackingQueryParams: [(hostSuffix: String, params: Set<String>)] = [
        ("x.com", ["s", "t"]),
        ("twitter.com", ["s", "t"]),
        ("youtube.com", ["t", "feature", "si", "pp"]),
        ("youtu.be", ["t", "feature", "si", "pp"]),
        ("spotify.com", ["si"]),
        ("mp.weixin.qq.com", ["from", "isappinstalled"]),
        ("weixin.qq.com", ["from", "isappinstalled"]),
    ]

    public static func isTrackingQueryParam(_ name: String, host: String? = nil) -> Bool {
        let lower = name.lowercased()
        if lower.hasPrefix("utm_") || globalTrackingQueryParams.contains(lower) {
            return true
        }
        guard let normalizedHost = normalizedHostForParamScope(host) else {
            return false
        }
        for entry in hostScopedTrackingQueryParams {
            if normalizedHost == entry.hostSuffix || normalizedHost.hasSuffix(".\(entry.hostSuffix)") {
                if entry.params.contains(lower) {
                    return true
                }
            }
        }
        return false
    }

    private static func normalizedHostForParamScope(_ rawHost: String?) -> String? {
        guard var host = rawHost?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else {
            return nil
        }
        if host.hasPrefix("www.") {
            let stripped = String(host.dropFirst(4))
            if stripped.contains(".") {
                host = stripped
            }
        }
        return host
    }

    /// Produces a deterministic, idempotent deduplication key for any article URL:
    /// - Scheme-agnostic for `http://` and `https://` (`host + percentEncodedPath + sorted non-tracking query`)
    /// - Preserves custom non-HTTP(S) schemes (e.g. `readerpod-mail://`, `rsshub://`, `file://`)
    /// - Preserves percent-encoding in paths (e.g. `%2F` and `%3F` never collide with `/` or `?`)
    /// - Strips `www.` host prefix and default ports (`:80`, `:443`)
    /// - Strips trailing slashes, fragments, and universal / host-scoped tracking query parameters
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

        let hostForParams = components.host
        if let queryItems = components.queryItems {
            let kept = queryItems
                .filter { !isTrackingQueryParam($0.name, host: hostForParams) }
                .sorted { lhs, rhs in
                    let ln = lhs.name.lowercased()
                    let rn = rhs.name.lowercased()
                    if ln != rn { return ln < rn }
                    return (lhs.value ?? "") < (rhs.value ?? "")
                }
            components.queryItems = kept.isEmpty ? nil : kept
        }

        var encodedPath = components.percentEncodedPath
        while encodedPath.hasSuffix("/") {
            encodedPath.removeLast()
        }
        components.percentEncodedPath = encodedPath

        if isHTTPFamily, let host = components.host, !host.isEmpty {
            let formattedHost = (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]" : host
            var key = formattedHost
            if let port = components.port {
                key += ":\(port)"
            }
            if !encodedPath.isEmpty {
                key += encodedPath.hasPrefix("/") ? encodedPath : "/\(encodedPath)"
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

    /// Canonicalizes a fetchable URL string while keeping its `http`/`https` scheme and percent-encoded
    /// path intact, stripping only universal / host-scoped tracking parameters, fragments, and trailing slashes.
    public static func canonicalizedFetchURLString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        var encodedPath = components.percentEncodedPath
        while encodedPath.count > 1 && encodedPath.hasSuffix("/") {
            encodedPath.removeLast()
        }
        if encodedPath == "/" {
            encodedPath = ""
        }
        components.percentEncodedPath = encodedPath
        let hostForParams = components.host
        if let queryItems = components.queryItems {
            let filtered = queryItems.filter { !isTrackingQueryParam($0.name, host: hostForParams) }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        components.fragment = nil
        return components.string ?? url.absoluteString
    }
}
