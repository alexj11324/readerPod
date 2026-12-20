import Foundation

/// Links built for the installed app and its currently selected service.
public enum ReaderPodLinks {
    public static func saveURL(appScheme: String, queryItems: [URLQueryItem]) -> URL? {
        var components = URLComponents()
        components.scheme = appScheme
        components.host = "save"
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        return components.url
    }

    public static func libraryCommand(baseURL: URL) -> String? {
        guard baseURL.scheme?.lowercased() == "https" else { return nil }
        let url = baseURL.appendingPathComponent("library").absoluteString.replacingOccurrences(of: "'", with: "%27")
        return "curl -H 'Authorization: Bearer <YOUR_API_TOKEN>' '\(url)'"
    }
}
